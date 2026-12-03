<?php
/**
 * ARM's server half: PHP faults on this site, through the bundled ARM PHP SDK.
 *
 * @package CitadelArm
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

/**
 * Starts `Citadel\Arm\Arm` — the same package a hand-built PHP app installs,
 * bundled in `sdk/` — with this site's settings and what it runs on.
 *
 * What it reports on WordPress: uncaught exceptions, fatal errors (including
 * the ones WordPress answers with its "critical error" page), and any request
 * that ends in a 5xx — which is how a `wp_die()` with a 500 shows up. Not PHP
 * warnings: on a WordPress site those come from plugins nobody here wrote, at
 * a volume that would bury the faults. Not slow requests either: wp-admin is
 * slow by nature.
 *
 * It never breaks the site. The SDK sends once, at the end of the request,
 * with a two-second ceiling, after the visitor has the page where PHP-FPM
 * allows, and swallows its own failures; starting it is wrapped here too.
 */
final class Citadel_Arm_Server {

	const SITE_OPTION = 'citadel_arm_site';

	/** @var bool */
	private static $started = false;

	/**
	 * Starts the SDK when the site is configured and PHP can run it.
	 *
	 * @param array<string, mixed> $settings From Citadel_Arm_Settings::get().
	 * @return bool Whether it started.
	 */
	public static function start( array $settings ) {
		if ( self::$started || ! Citadel_Arm_Settings::is_configured( $settings ) ) {
			return self::$started;
		}
		// The SDK is PHP 8.1 code: loading it on older PHP would be a parse
		// error, which is the one thing this plugin must never cause.
		if ( PHP_VERSION_ID < 80100 ) {
			return false;
		}
		$autoload = __DIR__ . '/../sdk/autoload.php';
		if ( ! is_file( $autoload ) ) {
			return false;
		}
		try {
			require_once $autoload;
			$wp_type = function_exists( 'wp_get_environment_type' ) ? wp_get_environment_type() : '';
			\Citadel\Arm\Arm::init( self::options( $settings, $wp_type, self::site() ) );
			self::$started = true;
		} catch ( \Throwable $error ) {
			// Not started is the answer; the site carries on.
			return false;
		}
		return true;
	}

	/**
	 * The SDK's options. Pure: everything it needs is passed in.
	 *
	 * @param array<string, mixed> $settings Sanitised settings.
	 * @param string               $wp_type  wp_get_environment_type().
	 * @param array<string, mixed> $site     From site().
	 * @return array<string, mixed>
	 */
	public static function options( array $settings, $wp_type, array $site ) {
		$options = array(
			'client_id'      => $settings['client_id'],
			'ingest_key'     => $settings['ingest_key'],
			'ingest_url'     => $settings['ingest_url'],
			'environment'    => Citadel_Arm_Settings::environment( $settings, $wp_type ),
			'service'        => 'wordpress',
			'root'           => defined( 'ABSPATH' ) ? ABSPATH : null,
			'capture_errors' => E_RECOVERABLE_ERROR,
			'slow_ms'        => 0,
			'tags'           => self::context( $site ),
		);
		if ( '' !== $settings['target'] ) {
			$options['target'] = $settings['target'];
		}
		if ( isset( $site['release'] ) && '' !== $site['release'] ) {
			$options['release'] = (string) $site['release'];
		}
		return $options;
	}

	/**
	 * What the site runs, as tags on every capture: the first thing anyone
	 * asks about a WordPress fault is which plugin and which version.
	 *
	 * @param array<string, mixed> $site From site().
	 * @return array<string, string>
	 */
	public static function context( array $site ) {
		$tags = array( 'php.version' => PHP_VERSION );
		foreach ( array(
			'wordpress' => 'wp.version',
			'theme'     => 'wp.theme',
			'plugins'   => 'wp.plugins',
		) as $from => $to ) {
			if ( isset( $site[ $from ] ) && '' !== $site[ $from ] ) {
				$tags[ $to ] = (string) $site[ $from ];
			}
		}
		return $tags;
	}

	/**
	 * Keeps the site snapshot current: when a plugin or theme changes, and
	 * once in the admin if there is none.
	 */
	public static function register() {
		foreach ( array( 'activated_plugin', 'deactivated_plugin', 'switch_theme', 'upgrader_process_complete' ) as $hook ) {
			add_action( $hook, array( __CLASS__, 'refresh_site' ), 99 );
		}
		add_action(
			'admin_init',
			static function () {
				if ( ! is_array( get_option( self::SITE_OPTION ) ) ) {
					self::refresh_site();
				}
			}
		);
	}

	/**
	 * The last snapshot of what the site runs.
	 *
	 * Read from an option rather than worked out per request: reading every
	 * active plugin's header is file I/O on each page, for values that change
	 * only when somebody installs or updates something — which is exactly when
	 * refresh_site() runs.
	 *
	 * @return array<string, mixed>
	 */
	public static function site() {
		$site = get_option( self::SITE_OPTION, array() );
		$site = is_array( $site ) ? $site : array();
		// Core's own version is always current; it is a global, not a file read.
		if ( isset( $GLOBALS['wp_version'] ) ) {
			$site['wordpress'] = (string) $GLOBALS['wp_version'];
		}
		return $site;
	}

	/**
	 * Records the active theme and plugins with their versions.
	 */
	public static function refresh_site() {
		try {
			if ( ! function_exists( 'get_plugins' ) ) {
				require_once ABSPATH . 'wp-admin/includes/plugin.php';
			}
			$all     = get_plugins();
			$active  = (array) get_option( 'active_plugins', array() );
			$plugins = array();
			foreach ( $active as $file ) {
				if ( isset( $all[ $file ] ) ) {
					$plugins[] = dirname( $file ) === '.' ? basename( $file, '.php' ) : dirname( $file );
					$plugins[ count( $plugins ) - 1 ] .= '@' . $all[ $file ]['Version'];
				}
			}
			sort( $plugins );
			$theme = wp_get_theme();
			update_option(
				self::SITE_OPTION,
				self::snapshot( $theme->get_stylesheet(), (string) $theme->get( 'Version' ), $plugins ),
				true
			);
		} catch ( \Throwable $error ) {
			// A missing snapshot is fewer tags, never a broken admin.
			return;
		}
	}

	/**
	 * The snapshot's shape. Pure.
	 *
	 * @param string       $theme         Theme stylesheet (slug).
	 * @param string       $theme_version Its version.
	 * @param list<string> $plugins       `slug@version`, sorted.
	 * @return array<string, string>
	 */
	public static function snapshot( $theme, $theme_version, array $plugins ) {
		$list = implode( ',', $plugins );
		// One tag value; the SDK caps a value at 2,000 characters, and a cut
		// mid-name would read as a plugin that does not exist.
		if ( strlen( $list ) > 1900 ) {
			$list = substr( $list, 0, strrpos( substr( $list, 0, 1900 ), ',' ) ) . ',…';
		}
		return array(
			'theme'   => '' === $theme_version ? $theme : $theme . '@' . $theme_version,
			'release' => '' === $theme_version ? '' : $theme . '@' . $theme_version,
			'plugins' => $list,
		);
	}
}
