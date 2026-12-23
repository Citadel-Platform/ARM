import 'dart:convert';

import 'package:googleapis/firestore/v1.dart' as firestore_api;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Firestore's REST surface as this service uses it, in memory: get, patch,
/// commit with preconditions and masks, transactions, and ordered queries with
/// range filters, cursors and limits. Types sort apart, as they do for real.
final class FakeFirestore {
  FakeFirestore([
    Map<String, Map<String, Object?>>? documents,
    List<String>? requests,
  ]) : store = <String, Map<String, Object?>>{...?documents},
       requests = requests ?? <String>[];

  final Map<String, Map<String, Object?>> store;
  final List<String> requests;

  /// Answers a query combining an equality with an ordering as Firestore does
  /// when the composite index was never created.
  bool missingCompositeIndex = false;

  /// Documents returned by queries, which is what a client is billed for.
  int documentsRead = 0;

  /// Fails the next commit as contention would, once per count.
  int abortCommits = 0;

  firestore_api.FirestoreApi get api =>
      firestore_api.FirestoreApi(MockClient(_answer));

  Map<String, Object?>? fields(String name) =>
      store[name]?['fields'] as Map<String, Object?>?;

  Future<http.Response> _answer(http.Request request) async {
    final path = Uri.decodeFull(request.url.path);
    requests.add('${request.method} $path?${request.url.query}');
    final name = path.replaceFirst('/v1/', '');
    if (request.method == 'GET') {
      final document = store[name];
      return document == null ? _error(404, 'not found') : _json(document);
    }
    if (request.method == 'PATCH') {
      if (!store.containsKey(name) &&
          request.url.queryParameters['currentDocument.exists'] == 'true') {
        return _error(404, 'not found');
      }
      _writes += 1;
      final body = jsonDecode(request.body) as Map<String, Object?>;
      _write(
        name,
        body['fields'] as Map<String, Object?>? ?? const <String, Object?>{},
        request.url.queryParametersAll['updateMask.fieldPaths'],
      );
      return _json(store[name]!);
    }
    final body = request.body.isEmpty
        ? const <String, Object?>{}
        : jsonDecode(request.body) as Map<String, Object?>;
    if (name.endsWith(':beginTransaction')) {
      return _json(<String, Object?>{'transaction': 'dHg='});
    }
    if (name.endsWith(':rollback')) return _json(const <String, Object?>{});
    if (name.endsWith(':batchGet')) {
      return _json(<Object?>[
        for (final Object? wanted in body['documents']! as List<Object?>)
          store.containsKey(wanted)
              ? <String, Object?>{'found': store[wanted]}
              : <String, Object?>{'missing': wanted},
      ]);
    }
    if (name.endsWith(':commit')) return _commit(body);
    if (name.endsWith(':runQuery')) {
      return _query(
        name.substring(0, name.length - ':runQuery'.length),
        body['structuredQuery']! as Map<String, Object?>,
      );
    }
    return _error(404, 'not found');
  }

  http.Response _commit(Map<String, Object?> body) {
    if (abortCommits > 0) {
      abortCommits -= 1;
      return _error(409, 'contention');
    }
    final writes = (body['writes']! as List<Object?>)
        .cast<Map<String, Object?>>();
    for (final write in writes) {
      final name =
          write['delete'] as String? ??
          (write['update']! as Map<String, Object?>)['name']! as String;
      final Object? exists =
          (write['currentDocument'] as Map<String, Object?>?)?['exists'];
      final Object? updateTime =
          (write['currentDocument'] as Map<String, Object?>?)?['updateTime'];
      if (updateTime != null && updateTime != store[name]?['updateTime']) {
        return _error(400, 'the document has changed');
      }
      if (exists == false && store.containsKey(name)) {
        return _error(409, 'already exists');
      }
      if (exists == true && !store.containsKey(name)) {
        return _error(404, 'not found');
      }
    }
    _writes += 1;
    for (final write in writes) {
      if (write['delete'] case final String name) {
        store.remove(name);
        continue;
      }
      final update = write['update']! as Map<String, Object?>;
      _write(
        update['name']! as String,
        update['fields'] as Map<String, Object?>? ?? const <String, Object?>{},
        ((write['updateMask'] as Map<String, Object?>?)?['fieldPaths']
                as List<Object?>?)
            ?.cast<String>(),
      );
    }
    return _json(<String, Object?>{
      'writeResults': <Object?>[
        for (final _ in writes) <String, Object?>{'updateTime': _time()},
      ],
    });
  }

  var _writes = 0;
  String _time() =>
      DateTime.utc(2026).add(Duration(milliseconds: _writes)).toIso8601String();

  void _write(String name, Map<String, Object?> fields, List<String>? mask) {
    final Map<String, Object?> next = mask == null
        ? <String, Object?>{}
        : <String, Object?>{...?this.fields(name)};
    if (mask == null) {
      next.addAll(fields);
    } else {
      for (final path in mask) {
        final key = path.replaceAll('`', '');
        fields.containsKey(key) ? next[key] = fields[key] : next.remove(key);
      }
    }
    store[name] = <String, Object?>{
      'name': name,
      'fields': next,
      'updateTime': _time(),
    };
  }

  http.Response _query(String parent, Map<String, Object?> query) {
    final collection =
        ((query['from']! as List<Object?>).single
                as Map<String, Object?>)['collectionId']!
            as String;
    final where = query['where'] as Map<String, Object?>?;
    final composite = where?['compositeFilter'] as Map<String, Object?>?;
    final filters = <Map<String, Object?>>[
      for (final Object? filter
          in (composite?['filters'] as List<Object?>?) ?? <Object?>[?where])
        (filter! as Map<String, Object?>)['fieldFilter']!
            as Map<String, Object?>,
    ];
    final orders = (query['orderBy'] as List<Object?>? ?? const <Object?>[])
        .cast<Map<String, Object?>>();
    if (missingCompositeIndex &&
        orders.isNotEmpty &&
        filters.any((filter) => filter['op'] == 'EQUAL')) {
      return _error(400, 'The query requires an index.');
    }
    String fieldOf(Map<String, Object?> holder) =>
        (holder['field']! as Map<String, Object?>)['fieldPath']! as String;
    Object? valueOf(Map<String, Object?> document, String field) =>
        field == '__name__'
        ? <String, Object?>{'referenceValue': document['name']}
        : (document['fields']! as Map<String, Object?>)[field];

    int compareDocuments(Map<String, Object?> a, Map<String, Object?> b) {
      for (final order in orders) {
        final field = fieldOf(order);
        final result = _compare(valueOf(a, field), valueOf(b, field));
        if (result != 0) {
          return order['direction'] == 'DESCENDING' ? -result : result;
        }
      }
      return 0;
    }

    final found = <Map<String, Object?>>[
      for (final entry in store.entries)
        if (entry.key.startsWith('$parent/$collection/') &&
            !entry.key.substring('$parent/$collection/'.length).contains('/'))
          if (filters.every((filter) {
            final value = valueOf(entry.value, fieldOf(filter));
            final wanted = filter['value'];
            if (value == null || _rank(value) != _rank(wanted)) return false;
            final order = _compare(value, wanted);
            return switch (filter['op']) {
              'EQUAL' => order == 0,
              'GREATER_THAN_OR_EQUAL' => order >= 0,
              'LESS_THAN_OR_EQUAL' => order <= 0,
              final Object? op => throw StateError('operator $op'),
            };
          }))
            if (orders.every((o) => valueOf(entry.value, fieldOf(o)) != null))
              entry.value,
    ]..sort(compareDocuments);

    final start = query['startAt'] as Map<String, Object?>?;
    Iterable<Map<String, Object?>> page = found;
    if (start != null) {
      final values = start['values']! as List<Object?>;
      page = found.skipWhile((document) {
        for (var i = 0; i < values.length; i += 1) {
          final order = _compare(
            valueOf(document, fieldOf(orders[i])),
            values[i],
          );
          if (order != 0) {
            return orders[i]['direction'] == 'DESCENDING'
                ? order > 0
                : order < 0;
          }
        }
        return start['before'] != true;
      });
    }
    final limited = page.take(query['limit'] as int? ?? found.length).toList();
    documentsRead += limited.length;
    return _json(<Object?>[
      if (limited.isEmpty)
        <String, Object?>{'readTime': '2026-01-01T00:00:00Z'},
      for (final document in limited) <String, Object?>{'document': document},
    ]);
  }

  static int _rank(Object? value) {
    final map = value! as Map<String, Object?>;
    if (map.containsKey('booleanValue')) return 1;
    if (map.containsKey('integerValue') || map.containsKey('doubleValue')) {
      return 2;
    }
    if (map.containsKey('timestampValue')) return 3;
    if (map.containsKey('stringValue')) return 4;
    return 5;
  }

  static int _compare(Object? a, Object? b) {
    final rank = _rank(a).compareTo(_rank(b));
    if (rank != 0) return rank;
    final left = (a! as Map<String, Object?>).values.first;
    final right = (b! as Map<String, Object?>).values.first;
    if (_rank(a) == 3) {
      return DateTime.parse('$left').compareTo(DateTime.parse('$right'));
    }
    if (_rank(a) == 2) return num.parse('$left').compareTo(num.parse('$right'));
    return '$left'.compareTo('$right');
  }
}

http.Response _json(Object? body) => http.Response(
  jsonEncode(body),
  200,
  headers: const <String, String>{'content-type': 'application/json'},
);

http.Response _error(int code, String message) => http.Response(
  jsonEncode(<String, Object?>{
    'error': <String, Object?>{'code': code, 'message': message},
  }),
  code,
  headers: const <String, String>{'content-type': 'application/json'},
);
