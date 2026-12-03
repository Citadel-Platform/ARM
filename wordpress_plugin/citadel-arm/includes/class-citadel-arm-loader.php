<?php
/**
 * Puts ARM's browser half on the site's pages.
 *
 * @package CitadelArm
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

/**
 * Prints the same two script tags the Console's install shows for a hand-built
 * site, so a WordPress site and any other run exactly the same thing: Citadel
 * Core, then ARM, both from the ingest's origin.
 *
 * Deferred, so a slow or unreachable ingest never holds up the page; deferred
 * scripts still run in order, and ARM reads its settings from its own tag.
 * The cost is that an error thrown before they run — while the page is still
 * parsing — is not seen.
 */
final class Citadel_Arm_Loader {

	/**
	 * Hooks into the page head, early.
	 */
	public static function register() {
		add_action( 'wp_head', array( __CLASS__, 'print_tags' ), 1 );
	}

	/**
	 * Prints the tags, or nothing while the plugin is not configured.
	 */
	public static function print_tags() {
		$settings = Citadel_Arm_Settings::get();
		if ( ! Citadel_Arm_Settings::is_configured( $settings ) || is_feed() ) {
			return;
		}
		$wp_type = function_exists( 'wp_get_environment_type' ) ? wp_get_environment_type() : '';
		// phpcs:ignore WordPress.Security.EscapeOutput.OutputNotEscaped -- every value is escaped in tags().
		echo self::tags( $settings, $wp_type, self::release() );
	}

	/**
	 * The two tags. Pure: everything it needs is passed in. Each value is
	 * already validated by Citadel_Arm_Settings, and escaped here as well.
	 *
	 * @param array<string, mixed> $settings Sanitised settings.
	 * @param string               $wp_type  wp_get_environment_type().
	 * @param string               $release  What the site reports as its release.
	 */
	public static function tags( array $settings, $wp_type, $release ) {
		if ( ! Citadel_Arm_Settings::is_configured( $settings ) ) {
			return '';
		}
		$base       = $settings['ingest_url'] . '/sdk/v1/';
		$attributes = array(
			'data-client-id'   => $settings['client_id'],
			'data-ingest-key'  => $settings['ingest_key'],
			'data-ingest-url'  => $settings['ingest_url'],
			'data-environment' => Citadel_Arm_Settings::environment( $settings, $wp_type ),
		);
		if ( '' !== $settings['target'] ) {
			$attributes['data-target'] = $settings['target'];
		}
		if ( '' !== $release ) {
			$attributes['data-release'] = $release;
		}
		if ( $settings['ticket_prompt'] ) {
			$attributes['data-ticket-prompt'] = 'true';
		}
		$html = '<script id="citadel-arm-core" defer src="' . esc_url( $base . 'citadel-core.js' ) . '"></script>' . "\n"
			. '<script id="citadel-arm" defer src="' . esc_url( $base . 'arm.js' ) . '"';
		foreach ( $attributes as $name => $value ) {
			$html .= ' ' . $name . '="' . esc_attr( $value ) . '"';
		}
		return $html . "></script>\n";
	}

	/**
	 * The site's release, as ARM groups evidence by it: the theme's version,
	 * because on a WordPress site the theme is what the client changes.
	 */
	public static function release() {
		$site = Citadel_Arm_Server::site();
		return isset( $site['release'] ) ? (string) $site['release'] : '';
	}
}
