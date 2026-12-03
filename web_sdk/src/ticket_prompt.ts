/**
 * The one-click ticket prompt (00-10 ARM-4).
 *
 * After an unhandled error, and only when the project's Manifold helpdesk is
 * on, the visitor is asked once per page whether to open a ticket. OK asks
 * for an email, then posts to the ingest's `/v1/tickets`, linked to the case
 * the capture became and the visitor's session. Whether tickets are on is the
 * ingest's answer to `GET /v1/config`; a failed or slow answer means no
 * prompt, never a broken page.
 */

export interface TicketPromptDeps {
  clientId: string;
  ingestKey: string;
  ingestUrl: string;
  target?: string;
  fetchImpl: typeof fetch;
}

export interface TicketSubject {
  captureId: string;
  occurredAt: string;
  sessionId: string;
  message: string;
}

const emailPattern = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

export function isValidEmail(value: string): boolean {
  return value.length <= 200 && emailPattern.test(value.trim());
}

/** `ARM-yyyymmdd-XXXXXXXX`: the case id the ingest gives this capture. */
export async function armCaseIdFor(clientId: string, captureId: string, occurredAt: string): Promise<string> {
  const day = new Date(occurredAt);
  const date =
    `${day.getUTCFullYear().toString().padStart(4, '0')}` +
    `${(day.getUTCMonth() + 1).toString().padStart(2, '0')}` +
    `${day.getUTCDate().toString().padStart(2, '0')}`;
  const digest = await crypto.subtle.digest('SHA-1', new TextEncoder().encode(`${clientId}\n${captureId}`));
  const hex = Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
  return `ARM-${date}-${hex.slice(0, 8).toUpperCase()}`;
}

function joinUrl(base: string, path: string): string {
  return `${base.replace(/\/+$/, '')}/${path}`;
}

function requestIdFor(captureId: string): string {
  // One capture, one ticket: a second submit is the same request.
  const cleaned = `t_${captureId}`.replace(/[^A-Za-z0-9_-]/g, '_');
  return cleaned.length >= 8 ? cleaned.slice(0, 64) : cleaned.padEnd(8, '_');
}

export class TicketPrompt {
  private readonly deps: TicketPromptDeps;
  private ticketsOn: Promise<boolean> | null = null;
  private shown = false;

  constructor(deps: TicketPromptDeps) {
    this.deps = deps;
  }

  /** The ingest's answer, asked once per page. Any failure is "off". */
  ticketsEnabled(): Promise<boolean> {
    if (this.ticketsOn === null) {
      const { clientId, ingestKey, target } = this.deps;
      const query =
        `client=${encodeURIComponent(clientId)}&key=${encodeURIComponent(ingestKey)}` +
        (target === undefined ? '' : `&target=${encodeURIComponent(target)}`);
      this.ticketsOn = (async () => {
        try {
          const controller = new AbortController();
          const timer = setTimeout(() => controller.abort(), 4000);
          try {
            const response = await this.deps.fetchImpl(joinUrl(this.deps.ingestUrl, `v1/config?${query}`), {
              method: 'GET',
              signal: controller.signal,
            });
            if (!response.ok) return false;
            const body = (await response.json()) as { tickets?: unknown };
            return body.tickets === true;
          } finally {
            clearTimeout(timer);
          }
        } catch {
          return false;
        }
      })();
    }
    return this.ticketsOn;
  }

  /** Called after an unhandled capture. At most one dialog per page. */
  async offer(subject: TicketSubject): Promise<void> {
    if (this.shown) return;
    if (typeof document === 'undefined' || document.body === null) return;
    if (!(await this.ticketsEnabled())) return;
    if (this.shown) return;
    this.shown = true;
    this.render(subject);
  }

  /** Posts the ticket. Same capture → same requestId → the ingest answers 200, not a second ticket. */
  async send(subject: TicketSubject, contact: string): Promise<boolean> {
    const caseId = await armCaseIdFor(this.deps.clientId, subject.captureId, subject.occurredAt);
    try {
      const response = await this.deps.fetchImpl(joinUrl(this.deps.ingestUrl, 'v1/tickets'), {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          'X-Citadel-Client': this.deps.clientId,
          'X-ARM-Key': this.deps.ingestKey,
        },
        body: JSON.stringify({
          requestId: requestIdFor(subject.captureId),
          title: `Problem on ${location?.pathname ?? 'the site'}`.slice(0, 200),
          description: `A visitor reported an error and asked for help.\n\n${subject.message}`.slice(0, 10000),
          contact: contact.trim(),
          caseId,
          sessionId: subject.sessionId,
        }),
      });
      return response.status === 200 || response.status === 201;
    } catch {
      return false;
    }
  }

  private render(subject: TicketSubject): void {
    const host = document.createElement('div');
    host.setAttribute('data-citadel-arm-ticket', '');
    host.setAttribute('role', 'dialog');
    host.setAttribute('aria-modal', 'true');
    host.style.cssText =
      'position:fixed;right:16px;bottom:16px;z-index:2147483647;max-width:340px;padding:16px;' +
      'background:#fff;color:#111;border:1px solid #ccc;border-radius:8px;font:14px/1.4 system-ui,sans-serif;' +
      'box-shadow:0 4px 16px rgba(0,0,0,.2)';
    const text = document.createElement('p');
    text.style.margin = '0 0 12px';
    text.textContent = 'Something went wrong — open a ticket?';
    const buttons = document.createElement('div');
    buttons.style.cssText = 'display:flex;gap:8px;justify-content:flex-end';
    const cancel = document.createElement('button');
    cancel.type = 'button';
    cancel.textContent = 'Cancel';
    cancel.setAttribute('data-action', 'cancel');
    const ok = document.createElement('button');
    ok.type = 'button';
    ok.textContent = 'OK';
    ok.setAttribute('data-action', 'ok');
    buttons.append(cancel, ok);
    host.append(text, buttons);
    document.body.append(host);

    const close = (): void => host.remove();
    cancel.addEventListener('click', close);
    ok.addEventListener('click', () => {
      text.textContent = 'Your email, so we can reply:';
      const input = document.createElement('input');
      input.type = 'email';
      input.autocomplete = 'email';
      input.setAttribute('data-field', 'email');
      input.style.cssText = 'display:block;width:100%;box-sizing:border-box;margin:0 0 8px;padding:6px';
      const status = document.createElement('p');
      status.setAttribute('data-field', 'status');
      status.style.cssText = 'margin:0 0 8px;font-size:12px';
      text.after(input, status);
      ok.remove();
      const submit = document.createElement('button');
      submit.type = 'button';
      submit.textContent = 'Send';
      submit.setAttribute('data-action', 'send');
      buttons.append(submit);
      submit.addEventListener('click', () => {
        const email = input.value.trim();
        if (!isValidEmail(email)) {
          status.textContent = 'Enter a valid email address.';
          return;
        }
        submit.disabled = true;
        status.textContent = 'Sending…';
        void this.send(subject, email).then((sent) => {
          if (sent) {
            text.textContent = 'Thanks — your ticket is open. We will reply by email.';
            input.remove();
            status.remove();
            submit.remove();
            cancel.textContent = 'Close';
          } else {
            status.textContent = 'The ticket could not be sent. Try again.';
            submit.disabled = false;
          }
        });
      });
    });
  }
}
