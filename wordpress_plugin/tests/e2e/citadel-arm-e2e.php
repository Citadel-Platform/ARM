<?php
/**
 * Plugin Name: Citadel ARM e2e faults
 * Description: Test harness only — never installed on a client site. Makes
 * the faults the citadel-arm plugin must report, on request.
 *
 *   ?citadel_arm_e2e=throw   an uncaught exception while rendering
 *   ?citadel_arm_e2e=die     wp_die() with a 500
 *   ?citadel_arm_e2e=js      a browser error 1.5 s after load
 *
 * @package CitadelArm
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

add_action(
	'template_redirect',
	static function () {
		// phpcs:ignore WordPress.Security.NonceVerification.Recommended -- test harness.
		$fault = isset( $_GET['citadel_arm_e2e'] ) ? sanitize_key( wp_unslash( $_GET['citadel_arm_e2e'] ) ) : '';
		if ( 'throw' === $fault ) {
			throw new RuntimeException( 'citadel-arm e2e server fault' );
		}
		if ( 'die' === $fault ) {
			wp_die( 'citadel-arm e2e wp_die', 'Error', array( 'response' => 500 ) );
		}
		if ( 'js' === $fault ) {
			add_action(
				'wp_footer',
				static function () {
					echo "<script>setTimeout(function(){throw new Error('citadel-arm e2e browser fault')},1500)</script>\n";
				}
			);
		}
	}
);
