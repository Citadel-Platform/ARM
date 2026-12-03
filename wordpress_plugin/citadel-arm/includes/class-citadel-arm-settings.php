<?php
/**
 * The plugin's one option, and what each value may be.
 *
 * @package CitadelArm
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

/**
 * Settings are one array option, `citadel_arm`. Five values come from the
 * Console (ARM → Set up ARM → Issue the ingest key, the target's install).
 *
 * Unlike a value that merely has a better default, a wrong key or address
 * would leave the site silently unmonitored, so a save with one is refused
 * with a message and the previous settings kept (see validate()).
 */
final class Citadel_Arm_Settings {

	const OPTION = 'citadel_arm';

	/**
	 * @return array<string, mixed>
	 */
	public static function defaults() {
		return array(
			'client_id'     => '',
			'ingest_key'    => '',
			'ingest_url'    => '',
			'target'        => '',
			// Empty: WordPress's own environment type is sent.
			'environment'   => '',
			'ticket_prompt' => false,
		);
	}

	/**
	 * @return array<string, mixed>
	 */
	public static function get() {
		$stored = get_option( self::OPTION, array() );
		$result = self::validate( is_array( $stored ) ? $stored : array() );
		return $result['errors'] === array() ? $result['settings'] : self::defaults();
	}

	/**
	 * Whether the three values a sender needs are present. Nothing is sent and
	 * nothing is printed until they are.
	 *
	 * @param array<string, mixed> $settings From get().
	 */
	public static function is_configured( array $settings ) {
		return '' !== $settings['client_id'] && '' !== $settings['ingest_key'] && '' !== $settings['ingest_url'];
	}

	/**
	 * Checks submitted values. Returns the cleaned settings and, for each value
	 * that cannot be used, a message saying why. Unknown keys are dropped.
	 *
	 * All three Console values empty is allowed — that is switching ARM off on
	 * this site. One of them empty is not.
	 *
	 * @param array<string, mixed> $input Raw values.
	 * @return array{settings: array<string, mixed>, errors: array<string, string>}
	 */
	public static function validate( $input ) {
		$input  = is_array( $input ) ? $input : array();
		$out    = self::defaults();
		$errors = array();
		$text   = static function ( $key ) use ( $input ) {
			return isset( $input[ $key ] ) && is_scalar( $input[ $key ] ) ? trim( (string) $input[ $key ] ) : '';
		};

		$client = $text( 'client_id' );
		$key    = $text( 'ingest_key' );
		$url    = $text( 'ingest_url' );
		$off    = '' === $client && '' === $key && '' === $url;

		if ( ! $off ) {
			if ( ! preg_match( '/^[a-z0-9][a-z0-9-]{0,62}$/', $client ) ) {
				$errors['client_id'] = '' === $client
					? 'Enter the client ID from the Console.'
					: 'The client ID is lower-case letters, digits and "-", as the Console shows it.';
			}
			if ( '' === $key ) {
				$errors['ingest_key'] = 'Enter the ingest key from the Console.';
			} elseif ( ! preg_match( '/^[A-Za-z0-9_-]{1,200}$/', $key ) ) {
				// Anything else is a paste that caught something extra.
				$errors['ingest_key'] = 'The ingest key is letters, digits, "-" and "_" only. Copy it again from the Console.';
			}
			$origin = self::normalize_url( $url );
			if ( '' === $origin ) {
				$errors['ingest_url'] = '' === $url
					? 'Enter the ingest URL from the Console.'
					: 'The ingest URL must be an http:// or https:// address, like https://arm.example.run.app.';
			}
			$out['client_id']  = $client;
			$out['ingest_key'] = $key;
			$out['ingest_url'] = $origin;
		}

		$target = $text( 'target' );
		if ( '' !== $target && ! preg_match( '/^[a-z][a-z0-9-]{2,39}$/', $target ) ) {
			$errors['target'] = 'A target is 3–40 lower-case letters, digits or "-", starting with a letter. Leave it empty for "default".';
		} else {
			$out['target'] = $target;
		}

		$environment = $text( 'environment' );
		if ( '' !== $environment && ! preg_match( '/^[a-z][a-z0-9-]{0,39}$/', $environment ) ) {
			$errors['environment'] = 'An environment is lower-case letters, digits or "-", like production or staging.';
		} else {
			$out['environment'] = $environment;
		}

		$out['ticket_prompt'] = isset( $input['ticket_prompt'] )
			&& in_array( $input['ticket_prompt'], array( true, 1, '1', 'on', 'yes' ), true );

		return array(
			'settings' => $out,
			'errors'   => $errors,
		);
	}

	/**
	 * `scheme://host[:port]`, lower-cased, or '' when it is not an http(s)
	 * address. The ingest serves everything under its origin, so only the
	 * origin is kept.
	 *
	 * @param string $raw Pasted address.
	 */
	public static function normalize_url( $raw ) {
		$raw = trim( $raw );
		if ( '' === $raw || preg_match( '/\s/', $raw ) ) {
			return '';
		}
		$parts = wp_parse_url( $raw );
		if ( ! is_array( $parts ) || empty( $parts['host'] ) || empty( $parts['scheme'] ) ) {
			return '';
		}
		$scheme = strtolower( $parts['scheme'] );
		if ( 'https' !== $scheme && 'http' !== $scheme ) {
			return '';
		}
		if ( ! preg_match( '/^[A-Za-z0-9.-]+$/', $parts['host'] ) ) {
			return '';
		}
		$port = isset( $parts['port'] ) ? ':' . (int) $parts['port'] : '';
		return $scheme . '://' . strtolower( $parts['host'] ) . $port;
	}

	/**
	 * The environment sent: the one set here, else WordPress's own.
	 *
	 * @param array<string, mixed> $settings From get().
	 * @param string               $wp_type  wp_get_environment_type().
	 */
	public static function environment( array $settings, $wp_type ) {
		if ( '' !== $settings['environment'] ) {
			return $settings['environment'];
		}
		return in_array( $wp_type, array( 'production', 'staging', 'development', 'local' ), true ) ? $wp_type : 'production';
	}
}
