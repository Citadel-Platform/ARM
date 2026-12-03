<?php
/**
 * Settings → Citadel ARM.
 *
 * @package CitadelArm
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

/**
 * The settings screen, and the check that runs when it is saved.
 */
final class Citadel_Arm_Admin {

	const PAGE   = 'citadel-arm';
	const STATUS = 'citadel_arm_status';

	/** @var bool WordPress can run a sanitiser twice in one save. */
	private static $reported = false;

	/**
	 * Hooks the screen, the setting and the check on save.
	 */
	public static function register() {
		add_action( 'admin_menu', array( __CLASS__, 'menu' ) );
		add_action( 'admin_init', array( __CLASS__, 'settings' ) );
		add_action( 'add_option_' . Citadel_Arm_Settings::OPTION, array( __CLASS__, 'saved' ) );
		add_action( 'update_option_' . Citadel_Arm_Settings::OPTION, array( __CLASS__, 'saved' ) );
		add_filter( 'plugin_action_links_' . plugin_basename( CITADEL_ARM_PLUGIN_FILE ), array( __CLASS__, 'action_links' ) );
	}

	/**
	 * Adds the page under Settings.
	 */
	public static function menu() {
		add_options_page(
			__( 'Citadel ARM', 'citadel-arm' ),
			__( 'Citadel ARM', 'citadel-arm' ),
			'manage_options',
			self::PAGE,
			array( __CLASS__, 'render' )
		);
	}

	/**
	 * Registers the option with its validator.
	 */
	public static function settings() {
		register_setting(
			self::PAGE,
			Citadel_Arm_Settings::OPTION,
			array(
				'type'              => 'array',
				'sanitize_callback' => array( __CLASS__, 'sanitize_form' ),
				'default'           => Citadel_Arm_Settings::defaults(),
			)
		);
	}

	/**
	 * Accepts the form only when every value can be used. Otherwise each
	 * problem is said at the top of the screen and the stored settings are
	 * kept, so a mistyped key never replaces a working one.
	 *
	 * @param mixed $input Submitted values.
	 * @return array<string, mixed>
	 */
	public static function sanitize_form( $input ) {
		$input = is_array( $input ) ? $input : array();
		// An unticked box sends nothing.
		$input['ticket_prompt'] = ! empty( $input['ticket_prompt'] );
		$result = Citadel_Arm_Settings::validate( $input );
		if ( array() === $result['errors'] ) {
			return $result['settings'];
		}
		if ( ! self::$reported ) {
			self::$reported = true;
			foreach ( $result['errors'] as $field => $message ) {
				add_settings_error( Citadel_Arm_Settings::OPTION, 'citadel-arm-' . $field, $message, 'error' );
			}
			add_settings_error( Citadel_Arm_Settings::OPTION, 'citadel-arm-kept', __( 'Nothing was saved: the previous settings are still in use.', 'citadel-arm' ), 'warning' );
		}
		$stored = get_option( Citadel_Arm_Settings::OPTION, array() );
		return is_array( $stored ) ? $stored : Citadel_Arm_Settings::defaults();
	}

	/**
	 * After a save, asks the ingest whether it accepts this site's values —
	 * the same question the browser half asks before offering a ticket. It
	 * writes nothing, so checking never opens a case.
	 */
	public static function saved() {
		$settings = Citadel_Arm_Settings::get();
		if ( ! Citadel_Arm_Settings::is_configured( $settings ) ) {
			delete_option( self::STATUS );
			return;
		}
		$url = add_query_arg(
			array_filter(
				array(
					'client' => $settings['client_id'],
					'key'    => $settings['ingest_key'],
					'target' => $settings['target'],
				)
			),
			$settings['ingest_url'] . '/v1/config'
		);
		$response = wp_remote_get( $url, array( 'timeout' => 5 ) );
		$status   = is_wp_error( $response ) ? 0 : (int) wp_remote_retrieve_response_code( $response );
		$body     = is_wp_error( $response ) ? null : json_decode( (string) wp_remote_retrieve_body( $response ), true );
		update_option( self::STATUS, self::describe( $status, is_array( $body ) ? $body : null ) + array( 'at' => time() ), false );
	}

	/**
	 * What the ingest's answer means, in words. Pure.
	 *
	 * @param int                       $status HTTP status; 0 for no answer.
	 * @param array<string, mixed>|null $body   The decoded answer.
	 * @return array{ok: bool, message: string}
	 */
	public static function describe( $status, $body ) {
		if ( 0 === $status ) {
			return array(
				'ok'      => false,
				'message' => __( 'The ARM ingest did not answer. Check the ingest URL; the site is unaffected either way.', 'citadel-arm' ),
			);
		}
		if ( 401 === $status || 403 === $status ) {
			return array(
				'ok'      => false,
				'message' => __( 'The ARM ingest refused this client ID and key. Copy both again from the Console.', 'citadel-arm' ),
			);
		}
		if ( 200 !== $status || null === $body ) {
			return array(
				'ok'      => false,
				/* translators: %d: HTTP status */
				'message' => sprintf( __( 'The ARM ingest answered %d. Check the ingest URL.', 'citadel-arm' ), $status ),
			);
		}
		if ( true !== ( $body['targetKnown'] ?? false ) ) {
			return array(
				'ok'      => false,
				'message' => __( 'The key works, but the ingest does not know this target. Add it in the Console, or leave the target empty; a new target is seen within a minute.', 'citadel-arm' ),
			);
		}
		if ( 'ready' !== ( $body['evidence'] ?? '' ) ) {
			return array(
				'ok'      => false,
				'message' => __( 'The key works, but this client\'s ARM is not set up to store evidence yet. Finish ARM setup in the Console.', 'citadel-arm' ),
			);
		}
		return array(
			'ok'      => true,
			'message' => true === ( $body['tickets'] ?? false )
				? __( 'Connected: the ARM ingest accepts this site\'s errors, and tickets.', 'citadel-arm' )
				: __( 'Connected: the ARM ingest accepts this site\'s errors. Tickets are off for this client, so no visitor is offered one.', 'citadel-arm' ),
		);
	}

	/**
	 * "Settings" beside Deactivate on the Plugins screen.
	 *
	 * @param array<int, string> $links Existing links.
	 * @return array<int, string>
	 */
	public static function action_links( $links ) {
		array_unshift(
			$links,
			'<a href="' . esc_url( admin_url( 'options-general.php?page=' . self::PAGE ) ) . '">' . esc_html__( 'Settings', 'citadel-arm' ) . '</a>'
		);
		return $links;
	}

	/**
	 * The screen.
	 */
	public static function render() {
		if ( ! current_user_can( 'manage_options' ) ) {
			return;
		}
		$settings = Citadel_Arm_Settings::get();
		$status   = get_option( self::STATUS );
		$name     = Citadel_Arm_Settings::OPTION;
		$fields   = array(
			'client_id'   => array( __( 'Client ID', 'citadel-arm' ), '', __( 'The project\'s id in Citadel.', 'citadel-arm' ) ),
			'ingest_key'  => array( __( 'Ingest key', 'citadel-arm' ), '', __( 'Send-only: it can put errors in, never read them. Public by design — it appears in every page.', 'citadel-arm' ) ),
			'ingest_url'  => array( __( 'Ingest URL', 'citadel-arm' ), 'https://', __( 'An http:// or https:// address. Only the host is kept.', 'citadel-arm' ) ),
			'target'      => array( __( 'Target', 'citadel-arm' ), 'default', __( 'Which of the client\'s sites this is, as named in the Console. Empty reports as "default".', 'citadel-arm' ) ),
			'environment' => array( __( 'Environment', 'citadel-arm' ), 'production', __( 'Empty uses WordPress\'s own environment type.', 'citadel-arm' ) ),
		);
		?>
		<div class="wrap">
			<h1><?php esc_html_e( 'Citadel ARM', 'citadel-arm' ); ?></h1>
			<?php settings_errors( $name ); ?>

			<?php if ( is_array( $status ) && Citadel_Arm_Settings::is_configured( $settings ) ) : ?>
				<div class="notice <?php echo $status['ok'] ? 'notice-success' : 'notice-warning'; ?> inline" data-citadel-arm-status>
					<p><?php echo esc_html( $status['message'] ); ?></p>
				</div>
			<?php endif; ?>

			<form method="post" action="options.php">
				<?php settings_fields( self::PAGE ); ?>
				<p><?php esc_html_e( 'Every value is on Citadel Console → ARM → Set up ARM → Issue the ingest key, in this target\'s install.', 'citadel-arm' ); ?></p>
				<table class="form-table" role="presentation">
					<?php foreach ( $fields as $field => $field_text ) : ?>
						<tr>
							<th scope="row"><label for="citadel-arm-<?php echo esc_attr( $field ); ?>"><?php echo esc_html( $field_text[0] ); ?></label></th>
							<td>
								<input id="citadel-arm-<?php echo esc_attr( $field ); ?>" class="regular-text code" name="<?php echo esc_attr( $name . '[' . $field . ']' ); ?>" value="<?php echo esc_attr( $settings[ $field ] ); ?>" placeholder="<?php echo esc_attr( $field_text[1] ); ?>" autocomplete="off" spellcheck="false" />
								<p class="description"><?php echo esc_html( $field_text[2] ); ?></p>
							</td>
						</tr>
					<?php endforeach; ?>
					<tr>
						<th scope="row"><?php esc_html_e( 'Ticket prompt', 'citadel-arm' ); ?></th>
						<td>
							<label><input id="citadel-arm-ticket_prompt" type="checkbox" name="<?php echo esc_attr( $name ); ?>[ticket_prompt]" value="1" <?php checked( $settings['ticket_prompt'] ); ?> /> <?php esc_html_e( 'After an error, ask the visitor once whether to open a support ticket', 'citadel-arm' ); ?></label>
							<p class="description"><?php esc_html_e( 'Only asked when the client\'s helpdesk is on in Citadel.', 'citadel-arm' ); ?></p>
						</td>
					</tr>
				</table>
				<?php submit_button(); ?>
			</form>

			<h2><?php esc_html_e( 'What this sends', 'citadel-arm' ); ?></h2>
			<p><?php esc_html_e( 'From visitors\' browsers: script errors, failed requests and resources that did not load. From this server: uncaught exceptions, fatal errors and requests that end in a server error, with the WordPress, PHP, theme and plugin versions. Never form contents, cookies or request parameters.', 'citadel-arm' ); ?></p>
		</div>
		<?php
	}
}
