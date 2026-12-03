<?php
/**
 * Plugin Name:       Citadel ARM
 * Description:       Citadel's application monitoring for this site: errors in visitors' browsers and PHP faults on the server reach ARM, with the WordPress, PHP, theme and plugin versions they happened on. Optionally offers a visitor who hits an error a support ticket.
 * Version:           0.1.0
 * Requires at least: 5.7
 * Requires PHP:      8.1
 * Author:            Citadel
 * License:           Proprietary
 * Text Domain:       citadel-arm
 *
 * @package CitadelArm
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

define( 'CITADEL_ARM_PLUGIN_VERSION', '0.1.0' );
define( 'CITADEL_ARM_PLUGIN_FILE', __FILE__ );

require_once __DIR__ . '/includes/class-citadel-arm-settings.php';
require_once __DIR__ . '/includes/class-citadel-arm-loader.php';
require_once __DIR__ . '/includes/class-citadel-arm-server.php';
require_once __DIR__ . '/includes/class-citadel-arm-admin.php';

// As early as a plugin can: a fault in a plugin loaded after this one, or in
// the theme, is caught. A fault in a plugin loaded before it is not — see
// readme.txt.
Citadel_Arm_Server::start( Citadel_Arm_Settings::get() );
Citadel_Arm_Server::register();
Citadel_Arm_Loader::register();
Citadel_Arm_Admin::register();

register_activation_hook( __FILE__, array( 'Citadel_Arm_Server', 'refresh_site' ) );
