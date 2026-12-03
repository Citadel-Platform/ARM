<?php
/**
 * The plugin's pure parts, tested without WordPress: `php tests/run.php`.
 *
 * Only the few WordPress functions those parts call are defined here, each
 * doing what WordPress's own does for these inputs. Hooks, the settings
 * screen and the real sends are driven on the Docker WordPress site instead
 * (conduit/tool/wordpress_site, see README.md).
 */

define( 'ABSPATH', __DIR__ . '/' );

function wp_parse_url( $url ) {
	return parse_url( $url );
}
function esc_attr( $value ) {
	return htmlspecialchars( (string) $value, ENT_QUOTES, 'UTF-8' );
}
function esc_url( $value ) {
	return htmlspecialchars( (string) $value, ENT_QUOTES, 'UTF-8' );
}
function __( $text ) {
	return $text;
}
$GLOBALS['citadel_test_options'] = array();
function get_option( $name, $default = false ) {
	return $GLOBALS['citadel_test_options'][ $name ] ?? $default;
}

require __DIR__ . '/../citadel-arm/includes/class-citadel-arm-settings.php';
require __DIR__ . '/../citadel-arm/includes/class-citadel-arm-loader.php';
require __DIR__ . '/../citadel-arm/includes/class-citadel-arm-server.php';
require __DIR__ . '/../citadel-arm/includes/class-citadel-arm-admin.php';

$failures = 0;
$count    = 0;
function check( $name, $condition ) {
	global $failures, $count;
	$count++;
	if ( ! $condition ) {
		$failures++;
		fwrite( STDERR, "FAIL: $name\n" );
	}
}

$good = array(
	'client_id'     => ' gate-test-6 ',
	'ingest_key'    => 'arm-gate-test-6-abc_123',
	'ingest_url'    => 'HTTPS://ARM.Example.run.app/v1/captures?x=1',
	'target'        => 'shop-web',
	'environment'   => '',
	'ticket_prompt' => '1',
	'unknown'       => 'dropped',
);

// ------------------------------------------------------------------ settings

$ok = Citadel_Arm_Settings::validate( $good );
check( 'good values have no errors', array() === $ok['errors'] );
check( 'client trimmed', 'gate-test-6' === $ok['settings']['client_id'] );
check( 'ingest reduced to its origin', 'https://arm.example.run.app' === $ok['settings']['ingest_url'] );
check( 'ticket prompt read', true === $ok['settings']['ticket_prompt'] );
check( 'unknown key dropped', ! array_key_exists( 'unknown', $ok['settings'] ) );
check( 'configured', Citadel_Arm_Settings::is_configured( $ok['settings'] ) );

$off = Citadel_Arm_Settings::validate( array() );
check( 'all empty is switching off, not an error', array() === $off['errors'] );
check( 'off is unconfigured', ! Citadel_Arm_Settings::is_configured( $off['settings'] ) );
check( 'ticket prompt off by default', false === $off['settings']['ticket_prompt'] );

$empty_key = Citadel_Arm_Settings::validate( array( 'ingest_key' => '' ) + $good );
check( 'an empty key is refused', isset( $empty_key['errors']['ingest_key'] ) );
check( 'and says where to get one', false !== strpos( $empty_key['errors']['ingest_key'], 'Console' ) );

foreach ( array( 'javascript:alert(1)', 'arm.example.run.app', 'https://', 'ftp://arm.example', 'https://arm example.app' ) as $bad_url ) {
	$r = Citadel_Arm_Settings::validate( array( 'ingest_url' => $bad_url ) + $good );
	check( "malformed URL refused: $bad_url", isset( $r['errors']['ingest_url'] ) );
}
$r = Citadel_Arm_Settings::validate( array( 'ingest_key' => 'key"</script><script>alert(1)' ) + $good );
check( 'a key with markup is refused', isset( $r['errors']['ingest_key'] ) );
$r = Citadel_Arm_Settings::validate( array( 'client_id' => 'Gate Test' ) + $good );
check( 'a client id with spaces is refused', isset( $r['errors']['client_id'] ) );
$r = Citadel_Arm_Settings::validate( array( 'target' => 'Shop Web' ) + $good );
check( 'a bad target is refused', isset( $r['errors']['target'] ) );
$r = Citadel_Arm_Settings::validate( array( 'target' => '' ) + $good );
check( 'an empty target is the default', array() === $r['errors'] && '' === $r['settings']['target'] );
check( 'a port is kept', 'http://localhost:8791' === Citadel_Arm_Settings::normalize_url( 'http://localhost:8791/' ) );

$GLOBALS['citadel_test_options']['citadel_arm'] = array( 'ingest_url' => 'javascript:x' ) + $good;
check( 'a bad stored value reads as unconfigured', ! Citadel_Arm_Settings::is_configured( Citadel_Arm_Settings::get() ) );
$GLOBALS['citadel_test_options']['citadel_arm'] = $good;
check( 'a good stored value reads back', 'shop-web' === Citadel_Arm_Settings::get()['target'] );

check( 'environment from WordPress', 'staging' === Citadel_Arm_Settings::environment( $ok['settings'], 'staging' ) );
check( 'an unknown WordPress type is production', 'production' === Citadel_Arm_Settings::environment( $ok['settings'], 'weird' ) );
check( 'environment set here wins', 'uat' === Citadel_Arm_Settings::environment( array( 'environment' => 'uat' ) + $ok['settings'], 'staging' ) );

// -------------------------------------------------------------------- loader

check( 'nothing printed unconfigured', '' === Citadel_Arm_Loader::tags( $off['settings'], 'production', '' ) );
$tags = Citadel_Arm_Loader::tags( $ok['settings'], 'production', 'astra@4.8.1' );
check( 'core first', strpos( $tags, 'https://arm.example.run.app/sdk/v1/citadel-core.js' ) < strpos( $tags, '/sdk/v1/arm.js' ) );
check( 'both deferred', 2 === substr_count( $tags, ' defer ' ) );
check( 'client id', false !== strpos( $tags, 'data-client-id="gate-test-6"' ) );
check( 'key', false !== strpos( $tags, 'data-ingest-key="arm-gate-test-6-abc_123"' ) );
check( 'target', false !== strpos( $tags, 'data-target="shop-web"' ) );
check( 'environment', false !== strpos( $tags, 'data-environment="production"' ) );
check( 'release', false !== strpos( $tags, 'data-release="astra@4.8.1"' ) );
check( 'ticket prompt', false !== strpos( $tags, 'data-ticket-prompt="true"' ) );
$no_prompt = Citadel_Arm_Loader::tags( array( 'ticket_prompt' => false, 'target' => '' ) + $ok['settings'], 'production', '' );
check( 'no prompt attribute when off', false === strpos( $no_prompt, 'ticket-prompt' ) );
check( 'no target attribute for default', false === strpos( $no_prompt, 'data-target' ) );
check( 'no release attribute when unknown', false === strpos( $no_prompt, 'data-release' ) );

// -------------------------------------------------------------------- server

$site    = Citadel_Arm_Server::snapshot( 'astra', '4.8.1', array( 'contact-form-7@6.0', 'elementor@3.25.0' ) );
$site   += array( 'wordpress' => '6.7.1' );
$options = Citadel_Arm_Server::options( $ok['settings'], 'production', $site );
check( 'sdk gets the client', 'gate-test-6' === $options['client_id'] && 'https://arm.example.run.app' === $options['ingest_url'] );
check( 'sdk gets the target', 'shop-web' === $options['target'] );
check( 'sdk gets the release', 'astra@4.8.1' === $options['release'] );
check( 'no warnings captured', E_RECOVERABLE_ERROR === $options['capture_errors'] );
check( 'no slow-request captures', 0 === $options['slow_ms'] );
check( 'service is wordpress', 'wordpress' === $options['service'] );
check( 'wp version tag', '6.7.1' === $options['tags']['wp.version'] );
check( 'php version tag', PHP_VERSION === $options['tags']['php.version'] );
check( 'theme tag', 'astra@4.8.1' === $options['tags']['wp.theme'] );
check( 'plugins tag', 'contact-form-7@6.0,elementor@3.25.0' === $options['tags']['wp.plugins'] );
$default_target = Citadel_Arm_Server::options( array( 'target' => '' ) + $ok['settings'], 'production', array() );
check( 'no target option for default', ! array_key_exists( 'target', $default_target ) );
check( 'no release without a theme version', ! array_key_exists( 'release', $default_target ) );

$many = array();
for ( $i = 0; $i < 200; $i++ ) {
	$many[] = sprintf( 'plugin-number-%03d@1.0.0', $i );
}
$long = Citadel_Arm_Server::snapshot( 'astra', '', $many );
check( 'a long plugin list is capped', strlen( $long['plugins'] ) <= 1910 );
check( 'and cut between names', 1 === preg_match( '/@1\.0\.0,…$/', $long['plugins'] ) );
check( 'no release without a version', '' === $long['release'] );

check( 'unconfigured does not start', false === Citadel_Arm_Server::start( $off['settings'] ) );

// --------------------------------------------------------------------- admin

check( 'no answer', false === Citadel_Arm_Admin::describe( 0, null )['ok'] );
check( 'refused key', false !== strpos( Citadel_Arm_Admin::describe( 401, null )['message'], 'refused' ) );
check( 'unknown target', false !== strpos( Citadel_Arm_Admin::describe( 200, array( 'targetKnown' => false ) )['message'], 'target' ) );
check( 'not set up', false !== strpos( Citadel_Arm_Admin::describe( 200, array( 'targetKnown' => true, 'evidence' => 'notSetUp' ) )['message'], 'not set up' ) );
$ready = Citadel_Arm_Admin::describe( 200, array( 'targetKnown' => true, 'evidence' => 'ready', 'tickets' => false ) );
check( 'ready', true === $ready['ok'] && false !== strpos( $ready['message'], 'Tickets are off' ) );

fwrite( STDOUT, "$count checks, $failures failed\n" );
exit( $failures > 0 ? 1 : 0 );
