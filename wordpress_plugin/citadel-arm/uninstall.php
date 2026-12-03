<?php
/**
 * Removes what the plugin stored. Nothing it sent to Citadel is affected:
 * that lives in the client's ARM database and is managed from the Console.
 *
 * @package CitadelArm
 */

if ( ! defined( 'WP_UNINSTALL_PLUGIN' ) ) {
	exit;
}

delete_option( 'citadel_arm' );
delete_option( 'citadel_arm_site' );
delete_option( 'citadel_arm_status' );
