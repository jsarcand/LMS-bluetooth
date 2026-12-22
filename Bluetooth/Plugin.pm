package Plugins::Bluetooth::Plugin;

use strict;
use warnings;
use utf8;

use base qw(Slim::Plugin::OPMLBased);

use JSON::XS::VersionOneAndTwo qw(encode_json decode_json);
use Slim::Control::Request;
use Slim::Player::Client;
use Slim::Utils::Log;
use Slim::Utils::Prefs;

use Plugins::Bluetooth::Registry;
use Plugins::Bluetooth::BTIN;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.bluetooth',
	defaultLevel => 'INFO',
	description  => 'PLUGIN_BLUETOOTH',
});

my $prefs = preferences('plugin.bluetooth');
my %seen_logged;

my %ERRORS = (
	bad_id          => 'PLUGIN_BLUETOOTH_ERR_ID',
	bad_host        => 'PLUGIN_BLUETOOTH_ERR_HOST',
	bad_port        => 'PLUGIN_BLUETOOTH_ERR_PORT',
	bad_role        => 'PLUGIN_BLUETOOTH_ERR_ROLE',
	bad_player      => 'PLUGIN_BLUETOOTH_ERR_PLAYER',
	bad_drift       => 'PLUGIN_BLUETOOTH_ERR_DRIFT',
	duplicate_device => 'PLUGIN_BLUETOOTH_ERR_DUP',
	unknown_device  => 'PLUGIN_BLUETOOTH_ERR_DEVICE',
	unknown_link    => 'PLUGIN_BLUETOOTH_ERR_LINK',
	endpoint        => 'PLUGIN_BLUETOOTH_ERR_ENDPOINT',
	unknown_bridge  => 'PLUGIN_BLUETOOTH_ERR_BRIDGE',
	bridge_in_use   => 'PLUGIN_BLUETOOTH_ERR_BRIDGE_USED',
	bad_address     => 'PLUGIN_BLUETOOTH_ERR_ADDRESS',
	bad_profile     => 'PLUGIN_BLUETOOTH_ERR_PROFILE',
	bad_setting     => 'PLUGIN_BLUETOOTH_ERR_SETTING',
	unsupported_profile => 'PLUGIN_BLUETOOTH_ERR_SUB_PROFILE',
	missing_helper  => 'PLUGIN_BLUETOOTH_ERR_HELPER',
	no_readback     => 'PLUGIN_BLUETOOTH_ERR_SUB_ANSWER',
	bad_url         => 'PLUGIN_BLUETOOTH_ERR_URL',
	bad_token       => 'PLUGIN_BLUETOOTH_ERR_TOKEN',
);

sub getDisplayName { 'PLUGIN_BLUETOOTH' }

sub initPlugin {
	my $class = shift;

	$prefs->init({
		bridges       => [],
		devices       => [],
		links         => [],
		voice_enabled => 0,
		voice_url     => Plugins::Bluetooth::Registry::voice_url_default(),
		voice_token   => '',
	});

	$class->SUPER::initPlugin(
		tag    => 'bluetooth',
		menu   => 'extras',
		weight => 85,
		type   => 'link',
		feed   => \&_extrasFeed,
		is_app => 0,
	);
	Slim::Utils::Log->setLogLevelForCategory('plugin.bluetooth', 'INFO');
	# Material reads this icon name. MTL_icon_bluetooth becomes the bluetooth glyph.
	if (main::WEBUI) {
		Slim::Web::Pages->addPageLinks('icons', {
			$class->getDisplayName => 'html/images/MTL_icon_bluetooth.png',
		});
	}
	require Slim::Utils::Timers;
	# No scan at startup. A scan runs only while the Bluetooth menu is open.
	_stop_le_scan();
	_arm_link_watch();

	Slim::Control::Request::addDispatch(
		['bluetooth', 'bridges'],
		[0, 1, 1, \&_cmdBridges]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'bridge', 'add', '_id', '_host', '_port', '_name'],
		[0, 0, 1, \&_cmdBridgeAdd]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'bridge', 'remove', '_id'],
		[0, 0, 1, \&_cmdBridgeRemove]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'devices'],
		[0, 1, 1, \&_cmdDevices]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'device', 'add', '_id', '_name', '_role'],
		[0, 0, 1, \&_cmdDeviceAdd]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'device', 'remove', '_id'],
		[0, 0, 1, \&_cmdDeviceRemove]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'attach', '_id', '_player', '_drift'],
		[0, 0, 1, \&_cmdAttach]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'detach', '_id', '_player'],
		[0, 0, 1, \&_cmdDetach]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'drift', '_id', '_player', '_drift'],
		[0, 0, 1, \&_cmdDrift]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'endpoint', 'open', '_id'],
		[0, 0, 1, \&_cmdEndpointOpen]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'endpoint', 'close', '_id'],
		[0, 0, 1, \&_cmdEndpointClose]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'endpoint', 'wake', '_id', '_wake'],
		[0, 0, 1, \&_cmdEndpointWake]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'page'],
		[0, 1, 1, \&_cmdPage]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'scan'],
		[0, 1, 1, \&_cmdScan]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'menu'],
		[0, 1, 1, \&_menu]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'input', 'use', '_id'],
		[1, 0, 1, \&_cmdInputUse]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'sub', 'settings'],
		[1, 1, 1, \&_cmdSubSettings]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'sub', 'set', '_id', '_setting', '_value'],
		[0, 0, 1, \&_cmdSubSet]
	);
	Slim::Control::Request::addDispatch(
		['bluetooth', 'sub', 'close'],
		[0, 0, 1, \&_cmdSubClose]
	);

	Slim::Utils::Timers::setTimer(undef, time() + 1, \&_register_scene_modules);

	# WaveInput leaves arecord running after a Bluetooth input is stopped.
	Slim::Control::Request::subscribe(\&_onPlaylistEvent, [['playlist'], ['stop', 'pause', 'clear']]);
	Slim::Control::Request::subscribe(\&_onMixerVolume, [['mixer'], ['volume']]);

	# AVRCP titles are read in another process. This thread only stats a file.
	_start_meta_watcher();
	_arm_meta_poll();
	# Headphone buttons are delivered to the AVRCP player in that process.
	_start_keys_watcher();
	# Voice audio stays off until the settings page turns it on.
	_sync_voice();

	# Headphone and speaker players follow the radio. This thread only reads files and pids.
	Slim::Control::Request::subscribe(\&_onEndpointPower, [['power']]);
	Slim::Control::Request::subscribe(\&_onEndpointClient, [['client'], ['new']]);
	_arm_endpoint_watch();
}

sub shutdownPlugin {
	Slim::Control::Request::unsubscribe(\&_onPlaylistEvent);
	Slim::Control::Request::unsubscribe(\&_onMixerVolume);
	Slim::Control::Request::unsubscribe(\&_onEndpointPower);
	Slim::Control::Request::unsubscribe(\&_onEndpointClient);
	_stop_endpoint_watch();
	_reap_arecord();
	_stop_meta_watcher();
	_stop_keys_watcher();
	_stop_voice_helper();
}

sub webPages {
	my $class = shift;
	if (main::WEBUI) {
		require Plugins::Bluetooth::Settings;
		Plugins::Bluetooth::Settings->new;
	}
	$class->SUPER::webPages();
}

sub state {
	return {
		bridges => $prefs->get('bridges') || [],
		devices => $prefs->get('devices') || [],
		links   => $prefs->get('links') || [],
	};
}

sub commit {
	my ($state) = @_;
	$prefs->set('bridges', $state->{bridges} || []);
	$prefs->set('devices', $state->{devices} || []);
	$prefs->set('links', $state->{links} || []);
}

sub players {
	my @rows;
	for my $client (Slim::Player::Client::clients()) {
		next unless $client && $client->id;
		push @rows, { id => $client->id, name => $client->name || $client->id };
	}
	return \@rows;
}

sub _notice {
	my ($error) = @_;
	return '' unless $error;
	my $token = $ERRORS{$error} || 'PLUGIN_BLUETOOTH_ERR';
	return Slim::Utils::Strings::string($token);
}

sub _fill {
	my ($request, $result) = @_;
	if (!$result->{ok}) {
		$request->addResult('ok', 0);
		$request->addResult('error', $result->{error} || 'error');
		return;
	}
	$request->addResult('ok', 1);
	my $view = Plugins::Bluetooth::Registry::view(state());
	my $i = 0;
	for my $row (@{ $view->{devices} }) {
		$request->addResultLoop('devices', $i, 'id', $row->{id});
		$request->addResultLoop('devices', $i, 'name', $row->{name});
		$request->addResultLoop('devices', $i, 'role', $row->{role});
		$request->addResultLoop('devices', $i, 'bridge_id', $row->{bridge_id});
		$request->addResultLoop('devices', $i, 'bridge_sync', $row->{bridge_sync});
		$i++;
	}
	$request->addResult('count', $i);
	my $j = 0;
	for my $link (@{ $view->{links} }) {
		$request->addResultLoop('links', $j, 'device_id', $link->{device_id});
		$request->addResultLoop('links', $j, 'player_id', $link->{player_id});
		$request->addResultLoop('links', $j, 'drift_ms', $link->{drift_ms});
		$request->addResultLoop('links', $j, 'timing', $link->{timing});
		$request->addResultLoop('links', $j, 'apart', $link->{apart});
		$request->addResultLoop('links', $j, 'delay_ms', $link->{delay_ms})
			if defined $link->{delay_ms};
		$j++;
	}
}

sub _finish {
	my ($request, $result) = @_;
	_fill($request, $result);
	$request->setStatusDone();
}

sub _cmdBridges {
	my $request = shift;
	$request->setStatusProcessing();
	my $view = Plugins::Bluetooth::Registry::view(state());
	my $i = 0;
	for my $row (@{ $view->{bridges} }) {
		$request->addResultLoop('bridges', $i, 'id', $row->{id});
		$request->addResultLoop('bridges', $i, 'name', $row->{name});
		$request->addResultLoop('bridges', $i, 'host', $row->{host});
		$request->addResultLoop('bridges', $i, 'port', $row->{port});
		$request->addResultLoop('bridges', $i, 'has_token', $row->{has_token});
		$i++;
	}
	$request->addResult('count', $i);
	$request->setStatusDone();
}

sub _cmdBridgeAdd {
	my $request = shift;
	$request->setStatusProcessing();
	my $state = state();
	my $result = Plugins::Bluetooth::Registry::add_bridge($state, {
		id    => $request->getParam('_id'),
		host  => $request->getParam('_host'),
		port  => $request->getParam('_port'),
		name  => $request->getParam('_name'),
	});
	commit($state) if $result->{ok};
	_finish($request, $result);
}

sub _cmdBridgeRemove {
	my $request = shift;
	$request->setStatusProcessing();
	my $state = state();
	my $result = Plugins::Bluetooth::Registry::remove_bridge($state, $request->getParam('_id'));
	commit($state) if $result->{ok};
	_finish($request, $result);
}

sub _cmdDevices {
	my $request = shift;
	$request->setStatusProcessing();
	# Known devices and the current input, from memory. No scan.
	my $json = _page_json($request);
	$request->addResult('page', $json) if $json;
	_finish($request, { ok => 1 });
}

# Cards, paired devices, and which input is active. Reads prefs and the last
# scan file only. Does not start a scan or a bluetoothctl process.
sub _page_json {
	my ($request) = @_;
	my %names;
	my $player_rows = players();
	for my $player (@$player_rows) {
		$names{ lc $player->{id} } = $player->{name};
		$names{ $player->{id} } = $player->{name};
	}
	my $state = state();
	my $opened = Plugins::Bluetooth::Registry::ensure_endpoints($state);
	if (@$opened) {
		commit($state);
		$log->info('endpoint opened ' . join(',', @$opened));
		_endpoint_apply();
	}
	my %live;
	for my $device (@{ $state->{devices} || [] }) {
		next unless $device && $device->{id};
		$live{$device->{id}} = _bt_connected($device->{address} || '') ? 1 : 0;
	}
	my $cards = Plugins::Bluetooth::Registry::cards($state, \%names, \%live);
	my $client = ($request && $request->can('client')) ? $request->client : undef;
	_mark_active($cards, $client ? $client->id : '');
	my $payload = {
		cards   => $cards,
		found   => found($state),
		players => $player_rows,
	};
	return eval { encode_json($payload) };
}

sub _add_page_result {
	my ($request) = @_;
	my $json = _page_json($request);
	if (!$json) {
		$request->addResult('ok', 0);
		$request->addResult('error', 'bad_page');
		return 0;
	}
	$request->addResult('ok', 1);
	$request->addResult('page', $json);
	return 1;
}

sub _cmdPage {
	my $request = shift;
	$request->setStatusProcessing();
	my $noscan = $request->getParam('noscan');
	# Material menus ask for noscan:1. Only the Bluetooth screen scans.
	if (defined $noscan && $noscan ne '' && $noscan ne '0') {
		if (!_add_page_result($request)) {
			$request->setStatusDone();
			return;
		}
		$request->setStatusDone();
		return;
	}
	if (_bluetooth_input_playing()) {
		_stop_le_scan();
	} else {
		_note_bluetooth_menu();
		launch_scan();
	}
	refresh_subs();
	if (!_add_page_result($request)) {
		$request->setStatusDone();
		return;
	}
	$request->setStatusDone();
}

sub _cmdScan {
	my $request = shift;
	$request->setStatusProcessing();
	if (_bluetooth_input_playing()) {
		_stop_le_scan();
		$request->addResult('ok', 0);
		$request->addResult('error', 'input_playing');
		$request->setStatusDone();
		return;
	}
	_note_bluetooth_menu();
	launch_scan();
	$request->addResult('ok', 1);
	$request->setStatusDone();
}

sub _cmdDeviceAdd {
	my $request = shift;
	$request->setStatusProcessing();
	my $fields = {
		id        => $request->getParam('_id'),
		name      => $request->getParam('_name'),
		role      => lc($request->getParam('_role') || ''),
		bridge_id => $request->getParam('bridge_id') || '',
		address   => $request->getParam('address') || '',
		profile   => $request->getParam('profile') || '',
	};
	if (!$fields->{address} && ($fields->{id} || '') =~ /^[0-9A-Fa-f:]{17}$/) {
		$fields->{address} = uc $fields->{id};
	}
	if (!$fields->{profile} && $fields->{role} eq 'subwoofer') {
		$fields->{profile} = ($fields->{name} || '') =~ /svs/i ? 'svs' : 'anthem-sub';
	}
	_change($request, 'add_device', $fields);
}

sub _cmdDeviceRemove {
	my $request = shift;
	$request->setStatusProcessing();
	_change($request, 'remove_device', { id => $request->getParam('_id') });
}

sub _cmdAttach {
	my $request = shift;
	$request->setStatusProcessing();
	_change($request, 'attach', {
		device_id => $request->getParam('_id'),
		player_id => $request->getParam('_player'),
		drift_ms  => $request->getParam('_drift'),
	});
}

sub _cmdDetach {
	my $request = shift;
	$request->setStatusProcessing();
	_change($request, 'detach', {
		device_id => $request->getParam('_id'),
		player_id => $request->getParam('_player'),
	});
}

sub _cmdDrift {
	my $request = shift;
	$request->setStatusProcessing();
	_change($request, 'drift', {
		device_id => $request->getParam('_id'),
		player_id => $request->getParam('_player'),
		drift_ms  => $request->getParam('_drift'),
	});
}

sub _cmdEndpointOpen {
	my $request = shift;
	$request->setStatusProcessing();
	_change($request, 'open_endpoint', { id => $request->getParam('_id') });
}

sub _cmdEndpointClose {
	my $request = shift;
	$request->setStatusProcessing();
	_change($request, 'close_endpoint', { id => $request->getParam('_id') });
}

sub _cmdEndpointWake {
	my $request = shift;
	$request->setStatusProcessing();
	_change($request, 'set_wake', {
		id   => $request->getParam('_id'),
		wake => $request->getParam('_wake'),
	});
}

sub _change {
	my ($request, $action, $fields) = @_;
	my $state = state();
	my $result = _mutate($state, $action, $fields);
	if (!$result->{ok}) {
		_finish($request, $result);
		return;
	}
	commit($state);
	_trace($action, $result);
	_after_endpoint($action, $result);
	my $pushed = _push_bridge($state, $action, $result);
	if (!$pushed) {
		_finish($request, $result);
		return;
	}
	# The page returns immediately. The CLI waits so the bridge answer is visible.
	$pushed->(sub {
		my ($sync) = @_;
		my $fresh = state();
		my $id = $result->{device}{id};
		Plugins::Bluetooth::Registry::mark_sync($fresh, $id, $sync) if $id;
		commit($fresh);
		$result->{bridge_sync} = $sync;
		_finish($request, $result);
	});
}

sub apply_form {
	my ($fields) = @_;
	my $action = $fields->{bt_action} || '';
	my $state = state();
	my $result;

	if ($action eq 'add_bridge') {
		my $spec = {
			id    => $fields->{bt_id},
			host  => $fields->{bt_host},
			port  => $fields->{bt_port},
			name  => $fields->{bt_name},
		};
		$spec->{token} = $fields->{bt_token} if defined $fields->{bt_token} && $fields->{bt_token} ne '';
		$result = Plugins::Bluetooth::Registry::add_bridge($state, $spec);
	}
	elsif ($action eq 'remove_bridge') {
		$result = Plugins::Bluetooth::Registry::remove_bridge($state, $fields->{bt_id});
	}
	elsif ($action eq 'add_device' || $action eq 'remove_device' || $action eq 'attach' || $action eq 'detach' || $action eq 'drift'
		|| $action eq 'open_endpoint' || $action eq 'close_endpoint' || $action eq 'set_wake' || $action eq 'update_device') {
		if ($action eq 'add_device') {
			if ((!defined $fields->{bt_address} || $fields->{bt_address} eq '')
				&& ($fields->{bt_id} || '') =~ /^[0-9A-Fa-f:]{17}$/) {
				$fields->{bt_address} = uc $fields->{bt_id};
			}
			if ((!defined $fields->{bt_profile} || $fields->{bt_profile} eq '')
				&& lc($fields->{bt_role} || '') eq 'subwoofer') {
				$fields->{bt_profile} = ($fields->{bt_name} || '') =~ /svs/i ? 'svs' : 'anthem-sub';
			}
		}
		my $spec = {
			id        => $fields->{bt_id},
			name      => $fields->{bt_name},
			role      => $fields->{bt_role},
			device_id => $fields->{bt_id},
			player_id => $fields->{bt_player},
			drift_ms  => $fields->{bt_drift},
			wake      => $fields->{bt_wake},
		};
		if ($action eq 'add_device') {
			$spec->{bridge_id} = $fields->{bt_bridge};
			$spec->{address} = $fields->{bt_address};
			$spec->{profile} = $fields->{bt_profile};
		}
		elsif ($action eq 'update_device') {
			$spec->{bridge_id} = $fields->{bt_bridge} if exists $fields->{bt_bridge};
			$spec->{address} = $fields->{bt_address} if exists $fields->{bt_address};
			$spec->{profile} = $fields->{bt_profile} if exists $fields->{bt_profile};
		}
		$result = _mutate($state, $action, $spec);
		if ($action eq 'add_device' && $result->{ok} && $fields->{bt_player}) {
			my $link = Plugins::Bluetooth::Registry::attach($state, {
				device_id => $result->{device}{id},
				player_id => $fields->{bt_player},
				drift_ms  => $fields->{bt_drift},
			});
			$result->{link} = $link->{link} if $link->{ok};
		}
	}
	elsif ($action eq 'use_input') {
		return use_input($fields->{bt_id}, $fields->{bt_player});
	}
	elsif ($action eq 'sub_set') {
		return apply_sub_setting({
			device  => $fields->{bt_id},
			setting => $fields->{bt_setting},
			value   => $fields->{bt_value},
		});
	}
	elsif ($action eq 'sub_read') {
		return read_sub($fields->{bt_id});
	}
	elsif ($action eq 'sub_close') {
		return close_sub_link($fields->{bt_id});
	}
	elsif ($action eq 'save_voice') {
		return save_voice($fields);
	}
	else {
		return { ok => 0, error => 'bad_id' };
	}

	commit($state) if $result->{ok};
	_trace($action, $result) if $result->{ok};
	_after_endpoint($action, $result);
	if ($result->{ok} && $action eq 'update_device' && $result->{address_changed}
		&& $result->{device} && $result->{device}{endpoint}) {
		_endpoint_apply();
	}
	if ($result->{ok}) {
		my $pushed = _push_bridge($state, $action, $result);
		$pushed->(sub {
			my ($sync) = @_;
			my $fresh = state();
			my $id = $result->{device} && $result->{device}{id};
			if ($id) {
				Plugins::Bluetooth::Registry::mark_sync($fresh, $id, $sync);
				commit($fresh);
			}
			$log->info('bridge sync ' . $sync . ' for ' . ($id || ''));
		}) if $pushed;
	}
	return $result;
}

sub _mutate {
	my ($state, $action, $fields) = @_;
	if ($action eq 'add_device') {
		return Plugins::Bluetooth::Registry::add_device($state, $fields);
	}
	if ($action eq 'remove_device') {
		my $mac = _device_mac($state, $fields->{id});
		my $result = Plugins::Bluetooth::Registry::remove_device($state, $fields->{id});
		_reap_arecord($mac) if $result->{ok};
		return $result;
	}
	if ($action eq 'attach') {
		return Plugins::Bluetooth::Registry::attach($state, $fields);
	}
	if ($action eq 'detach') {
		my $mac = _device_mac($state, $fields->{device_id});
		my $result = Plugins::Bluetooth::Registry::detach($state, $fields->{device_id}, $fields->{player_id});
		_reap_arecord($mac) if $result->{ok};
		return $result;
	}
	if ($action eq 'drift') {
		return Plugins::Bluetooth::Registry::set_drift(
			$state, $fields->{device_id}, $fields->{player_id}, $fields->{drift_ms}
		);
	}
	if ($action eq 'open_endpoint') {
		return Plugins::Bluetooth::Registry::open_endpoint($state, $fields->{id} || $fields->{device_id});
	}
	if ($action eq 'close_endpoint') {
		return Plugins::Bluetooth::Registry::close_endpoint($state, $fields->{id} || $fields->{device_id});
	}
	if ($action eq 'set_wake') {
		return Plugins::Bluetooth::Registry::set_wake($state, $fields->{id} || $fields->{device_id}, $fields->{wake});
	}
	if ($action eq 'update_device') {
		return Plugins::Bluetooth::Registry::update_device($state, $fields);
	}
	return { ok => 0, error => 'bad_id' };
}

sub _bridge_row {
	my ($state, $id) = @_;
	return undef unless $id;
	for my $bridge (@{ $state->{bridges} || [] }) {
		return $bridge if $bridge->{id} eq $id;
	}
	return undef;
}

sub _push_bridge {
	my ($state, $action, $result) = @_;
	return undef unless $result->{ok} && $result->{device};
	my $device = $result->{device};
	my $bridge = _bridge_row($state, $device->{bridge_id});
	return undef unless $bridge && $bridge->{host} && $bridge->{token};

	my ($path, $body);
	if ($action eq 'add_device') {
		$path = '/v1/devices/register';
		$body = encode_json({
			device_id => $device->{id},
			name      => $device->{name},
			transport => ($device->{role} eq 'input' || $device->{role} eq 'output') ? 'a2dp' : 'ble',
		});
	}
	elsif ($action eq 'remove_device') {
		$path = '/v1/devices/remove';
		$body = encode_json({ device_id => $device->{id} });
	}
	else {
		return undef;
	}

	my $url = 'http://' . $bridge->{host} . ':' . $bridge->{port} . $path;
	my $token = $bridge->{token};
	return sub {
		my ($done) = @_;
		require Slim::Networking::SimpleAsyncHTTP;
		my $http = Slim::Networking::SimpleAsyncHTTP->new(
			sub {
				my $response = shift;
				my $code = $response->code || 0;
				my $sync = 'ok';
				$sync = 'unauthorized' if $code == 401;
				$sync = 'missing' if $code == 404;
				$sync = 'rejected' if $code && $code !~ /^2/;
				$done->($sync);
			},
			sub {
				$done->('offline');
			},
			{ timeout => 3 }
		);
		$http->post(
			$url,
			Authorization  => 'Bearer ' . $token,
			'Content-Type' => 'application/json',
			$body,
		);
	};
}

my %SUB_FIELDS = (
	mode => { kind => 'choice', values => { music => 1, movie => 1, night => 1 } },
	level => { kind => 'int', min => 0, max => 100 },
	phase => { kind => 'int', min => 0, max => 180 },
	polarity => { kind => 'choice', values => { normal => 1, inverted => 1 } },
	lowpass => { kind => 'int', min => 35, max => 120 },
);

my $scene_modules_ready = 0;
my $scene_modules_tries = 0;

sub _register_scene_modules {
	return if $scene_modules_ready;
	$scene_modules_tries++;
	my $loaded = eval { require Plugins::Scenes::Plugin; 1 };
	if (!$loaded || !Plugins::Scenes::Plugin->can('addModule')) {
		Slim::Utils::Timers::setTimer(undef, time() + 2, \&_register_scene_modules)
			if $scene_modules_tries < 5;
		return;
	}
	$scene_modules_ready = 1;
	my @specs = (
		{
			id => 'bluetooth.sub.mode', title => 'Mode du caisson', desc => 'Musique, film ou nuit.',
			setting => 'mode',
			field => { id => 'mode', type => 'enum', label => 'Mode', values => [
				{ id => 'music', label => 'Musique' },
				{ id => 'movie', label => 'Film' },
				{ id => 'night', label => 'Nuit' },
			]},
		},
		{
			id => 'bluetooth.sub.level', title => 'Niveau du caisson', desc => 'De 0 à 100.',
			setting => 'level',
			field => { id => 'value', type => 'number', label => 'Niveau', min => 0, max => 100 },
		},
		{
			id => 'bluetooth.sub.phase', title => 'Phase du caisson', desc => 'De 0 à 180 degrés.',
			setting => 'phase',
			field => { id => 'value', type => 'number', label => 'Phase', min => 0, max => 180 },
		},
		{
			id => 'bluetooth.sub.polarity', title => 'Polarité du caisson', desc => 'Normale ou inversée.',
			setting => 'polarity',
			field => { id => 'polarity', type => 'enum', label => 'Polarité', values => [
				{ id => 'normal', label => 'Normale' },
				{ id => 'inverted', label => 'Inversée' },
			]},
		},
		{
			id => 'bluetooth.sub.lowpass', title => 'Passe-bas du caisson', desc => 'De 35 à 120 Hz.',
			setting => 'lowpass',
			field => { id => 'value', type => 'number', label => 'Passe-bas', min => 35, max => 120 },
		},
	);
	for my $spec (@specs) {
		my $setting = $spec->{setting};
		my $key = $spec->{field}{id};
		Plugins::Scenes::Plugin->addModule({
			id     => $spec->{id},
			title  => $spec->{title},
			group  => 'Caisson',
			desc   => $spec->{desc},
			params => [
				{ id => 'device', type => 'sub', label => 'Caisson' },
				$spec->{field},
			],
			run => sub {
				my ($client, $params, $done) = @_;
				$params = {} unless ref $params eq 'HASH';
				apply_sub_setting({
					device  => $params->{device},
					setting => $setting,
					value   => $params->{$key},
				});
				$done->() if $done;
			},
		});
	}
	return 1;
}

sub _device_by_id {
	my ($state, $id) = @_;
	my $want = lc($id || '');
	return unless $want ne '';
	for my $device (@{ $state->{devices} || [] }) {
		my $row_id = lc($device->{id} || '');
		my $address = lc($device->{address} || '');
		return $device if $row_id eq $want || $address eq $want;
	}
	return;
}

sub _mark_active {
	my ($cards, $player_id) = @_;
	return unless $player_id && ref $cards eq 'ARRAY';
	my $active = $prefs->get('active_input') || {};
	return unless ref $active eq 'HASH';
	my $want = lc($active->{lc $player_id} || '');
	return if $want eq '';
	for my $card (@$cards) {
		next unless $card && ($card->{role} || '') eq 'input';
		my $on = lc($card->{id} || '') eq $want ? 1 : 0;
		for my $row (@{ $card->{rows} || [] }) {
			next unless lc($row->{player_id} || '') eq lc $player_id;
			$row->{active} = $on;
		}
	}
}

# Play one linked input on a chosen player. The settings page passes the
# player id. The CLI passes the client that sent the command.
sub use_input {
	my ($id, $player_id) = @_;
	$id = '' unless defined $id;
	$player_id = '' unless defined $player_id;
	$id =~ s/^\s+|\s+$//g;
	$player_id =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'bad_id' } if $id eq '';
	return { ok => 0, error => 'bad_player' } if $player_id eq '';
	my $state = state();
	my $device = _device_by_id($state, $id);
	return { ok => 0, error => 'unknown_device' }
		unless $device && ($device->{role} || '') eq 'input';
	my $want = lc $player_id;
	my $linked = 0;
	for my $link (@{ $state->{links} || [] }) {
		$linked = 1 if lc($link->{device_id} || '') eq lc($device->{id})
			&& lc($link->{player_id} || '') eq $want;
	}
	return { ok => 0, error => 'unknown_link' } unless $linked;
	my $client = eval { Slim::Player::Client::getClient($player_id) };
	$client = eval { Slim::Player::Client::getClient($want) } unless $client;
	return { ok => 0, error => 'bad_player' } unless $client;
	my $player_key = lc($client->id || $want);
	my $active = $prefs->get('active_input') || {};
	$active = {} unless ref $active eq 'HASH';
	$active->{$player_key} = $device->{id};
	$prefs->set('active_input', $active);
	$log->info('input use name=' . ($device->{name} || '') . ' player=' . $player_key);
	# Raw PCM with a short arecord period. The btin handler also asks the
	# player to start after 32 KB, so a live source does not keep the
	# several-second remote buffer used for files.
	my $mac = uc($device->{address} || $device->{id});
	my $url = 'btin:bluealsa:DEV=' . $mac . ',PROFILE=a2dp,SRV=org.bluealsa';
	# The capture needs the adapter. Drop any menu scan before the stream starts.
	_stop_le_scan();
	_reap_arecord($mac);
	Slim::Control::Request::executeRequest($client, ['playlist', 'play', $url, $device->{name} || 'Bluetooth']);
	$log->info('input play url=' . $url . ' player=' . $player_key);
	return { ok => 1, notice => 'input', url => $url };
}

sub _cmdInputUse {
	my $request = shift;
	my $client = $request->client;
	my $id = $request->getParam('_id') || '';
	if (!$client || $id eq '') {
		$request->setStatusBadParams();
		return;
	}
	my $result = use_input($id, $client->id);
	if (!$result->{ok}) {
		$request->addResult('ok', 0);
		$request->addResult('error', $result->{error} || 'error');
		$request->setStatusDone();
		return;
	}
	$request->addResult('ok', 1);
	$request->addResult('url', $result->{url} || '');
	$request->setStatusDone();
}

sub apply_sub_setting {
	my ($spec) = @_;
	$spec = {} unless ref $spec eq 'HASH';
	my $setting = $spec->{setting} || '';
	my $field = $SUB_FIELDS{$setting};
	my $value = defined $spec->{value} ? $spec->{value} : '';
	$value =~ s/^\s+|\s+$//g if !ref $value;
	my $state = state();
	my $device = _device_by_id($state, $spec->{device});
	if (!$field || !$device || ($device->{role} || '') ne 'subwoofer') {
		$log->warn('sub rejected setting=' . $setting);
		return { ok => 0, error => 'bad_setting' };
	}
	if ($field->{kind} eq 'int') {
		return { ok => 0, error => 'bad_setting' } if $value !~ /^-?\d+$/;
		my $number = int($value);
		if ($number < $field->{min} || $number > $field->{max}) {
			$log->warn('sub rejected name=' . ($device->{name} || '') . ' setting=' . $setting);
			return { ok => 0, error => 'bad_setting' };
		}
		$value = $number;
	} elsif (!$field->{values}{$value}) {
		$log->warn('sub rejected name=' . ($device->{name} || '') . ' setting=' . $setting);
		return { ok => 0, error => 'bad_setting' };
	}
	if (!_is_anthem_sub($device)) {
		$log->warn('sub profile skipped name=' . ($device->{name} || '') . ' profile=' . ($device->{profile} || ''));
		return { ok => 0, error => 'unsupported_profile', sent => 0 };
	}
	# The helper runs in another process. This thread does not wait, and nothing
	# is stored until the sub echoes the value back.
	my $mac = uc($device->{address} || $device->{id} || '');
	my $live = _sub_ble_cmd('write', $mac, $setting, $value);
	if ($live && $live->{error} && $live->{error} eq 'missing_helper') {
		return { ok => 0, error => 'missing_helper', sent => 0 };
	}
	my $confirmed = ($live && $live->{ok} && !$live->{pending})
		? _accept_setting($setting, $live->{value})
		: undef;
	if (defined $confirmed) {
		_store_sub_setting($device->{id}, $setting, $confirmed);
		_cache_sub_value($mac, $setting, $confirmed);
		$log->info('sub wrote name=' . ($device->{name} || '') . ' setting=' . $setting . ' value=' . $confirmed);
		return { ok => 1, sent => 1, value => $confirmed };
	}
	if ($live && $live->{pending}) {
		_arm_write_harvest($device->{id}, $mac, $setting);
		return { ok => 1, sent => 0, pending => 1, value => $value };
	}
	$log->warn('sub write failed name=' . ($device->{name} || '') . ' setting=' . $setting . ' error=' . (($live && $live->{error}) || 'no_readback'));
	return { ok => 0, error => ($live && $live->{error}) || 'no_readback', sent => 0 };
}

sub _store_sub_setting {
	my ($device_id, $setting, $confirmed) = @_;
	return unless $device_id && defined $confirmed;
	my $stored = $prefs->get('sub_settings') || {};
	$stored = {} unless ref $stored eq 'HASH';
	my $row = $stored->{$device_id} || {};
	$row = {} unless ref $row eq 'HASH';
	$row->{$setting} = $confirmed;
	$stored->{$device_id} = $row;
	$prefs->set('sub_settings', $stored);
}

# MartinLogan and Paradigm share the ASCII profile. SVS is a different frame and is not sent.
sub _is_anthem_sub {
	my ($device) = @_;
	return 0 unless $device && ($device->{role} || '') eq 'subwoofer';
	my $profile = lc($device->{profile} || '');
	return 0 if $profile eq 'svs';
	return 1 if $profile eq 'anthem-sub' || $profile eq '';
	return 0;
}

# Keep a wire value only when it is one of the five panel fields.
sub _accept_setting {
	my ($setting, $value) = @_;
	my $field = $SUB_FIELDS{$setting} or return;
	return if !defined $value;
	if ($field->{kind} eq 'int') {
		return if $value !~ /^-?\d+$/;
		my $number = int($value);
		return if $number < $field->{min} || $number > $field->{max};
		return $number;
	}
	return if !$field->{values}{$value};
	return $value;
}

my %SUB_DEFAULTS = (
	mode     => 'music',
	level    => 0,
	phase    => 0,
	polarity => 'normal',
	lowpass  => 80,
);

# Stored settings for one sub, filled with defaults.
sub sub_settings_for {
	my ($device_id) = @_;
	my $stored = $prefs->get('sub_settings') || {};
	$stored = {} unless ref $stored eq 'HASH';
	my $row = $stored->{$device_id || ''};
	$row = {} unless ref $row eq 'HASH';
	my %out = %SUB_DEFAULTS;
	for my $key (keys %SUB_DEFAULTS) {
		$out{$key} = $row->{$key} if defined $row->{$key};
	}
	return \%out;
}

# Stored subwoofer values for the settings page. A finished helper file is
# shown when it is already there. This does not start a BLE read.
sub sub_panel {
	my ($device) = @_;
	return unless $device && ($device->{role} || '') eq 'subwoofer';
	my $settings = sub_settings_for($device->{id});
	my %panel = (
		mode      => $settings->{mode},
		level     => $settings->{level},
		phase     => $settings->{phase},
		polarity  => $settings->{polarity},
		lowpass   => $settings->{lowpass},
		source    => 'stored',
		readable  => _is_anthem_sub($device) ? 1 : 0,
		connected => 0,
		pending   => 0,
		error     => '',
		model     => '',
	);
	return \%panel unless $panel{readable};
	my $mac = uc($device->{address} || $device->{id} || '');
	return \%panel unless $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
	my ($dest) = _ble_paths('read', $mac, '');
	my $live = _read_ble_json($dest);
	return \%panel unless $live && ref $live eq 'HASH';
	if ($live->{ok} && ref $live->{settings} eq 'HASH') {
		for my $key (qw(mode level phase polarity lowpass)) {
			my $value = _accept_setting($key, $live->{settings}{$key});
			$panel{$key} = $value if defined $value;
		}
		$panel{source} = _sub_read_complete($live) ? 'live' : 'partial';
	}
	$panel{connected} = ($live->{ok} || $live->{connected}) ? 1 : 0;
	$panel{pending} = $live->{pending} ? 1 : 0;
	if ($live->{error} && $live->{error} ne 'pending') {
		$panel{error} = $live->{error};
	}
	$panel{model} = $live->{model} if $live->{model};
	return \%panel;
}

# One explicit read. The helper runs beside Lyrion and returns at once.
sub read_sub {
	my ($id) = @_;
	my $device = _device_by_id(state(), $id);
	return { ok => 0, error => 'unknown_device' }
		unless $device && ($device->{role} || '') eq 'subwoofer';
	return { ok => 0, error => 'unsupported_profile' } unless _is_anthem_sub($device);
	my $live = _sub_live_for($device);
	if ($live && $live->{error} && $live->{error} eq 'missing_helper') {
		return { ok => 0, error => 'missing_helper' };
	}
	my $settings = sub_settings_for($device->{id});
	_merge_sub_read($device->{id}, $settings, $live) if $live;
	my $pending = ($live && _sub_read_complete($live)) ? 0 : 1;
	return { ok => 1, pending => $pending };
}

# Release the helper link. Nothing is written to the subwoofer.
sub close_sub_link {
	my ($id) = @_;
	my $want = defined $id ? $id : '';
	$want =~ s/^\s+|\s+$//g;
	my $seen = 0;
	for my $device (@{ state()->{devices} || [] }) {
		next unless $device && ($device->{role} || '') eq 'subwoofer';
		next if $want ne '' && lc($device->{id} || '') ne lc $want;
		$seen = 1;
		_sub_ble_release($device->{address} || $device->{id});
	}
	return { ok => 0, error => 'unknown_device' } if $want ne '' && !$seen;
	return { ok => 1, notice => 'sub_closed' };
}

# Subs linked to the client player, with their settings.
# [playerid, ["bluetooth","sub","settings"]]
sub _cmdSubSettings {
	my $request = shift;
	my $client = $request->client;
	if (!$client) {
		$request->setStatusBadParams();
		return;
	}
	my $player_id = lc $client->id;
	my $state = state();
	my %mine = map { lc($_->{device_id} || '') => 1 }
		grep { lc($_->{player_id} || '') eq $player_id } @{ $state->{links} || [] };
	my $i = 0;
	for my $device (@{ $state->{devices} || [] }) {
		next unless ($device->{role} || '') eq 'subwoofer';
		next unless $mine{ lc($device->{id} || '') };
		my $settings = sub_settings_for($device->{id});
		my $live;
		if (_is_anthem_sub($device)) {
			$live = _sub_live_for($device);
			_merge_sub_read($device->{id}, $settings, $live);
		}
		my $complete = _sub_read_complete($live) ? 1 : 0;
		$request->addResultLoop('sub_loop', $i, 'id', $device->{id});
		$request->addResultLoop('sub_loop', $i, 'name', $device->{name} || $device->{id});
		for my $key (qw(mode level phase polarity lowpass)) {
			my $value = $settings->{$key};
			$value = $value + 0 if $SUB_FIELDS{$key}{kind} eq 'int';
			$request->addResultLoop('sub_loop', $i, $key, $value);
		}
		my $pending = ($live && $live->{pending} && !$complete) ? 1 : 0;
		$request->addResultLoop('sub_loop', $i, 'sent', 0);
		$request->addResultLoop('sub_loop', $i, 'live', $complete);
		$request->addResultLoop('sub_loop', $i, 'pending', $pending);
		$request->addResultLoop('sub_loop', $i, 'source', $complete ? 'live' : 'stored');
		$request->addResultLoop('sub_loop', $i, 'settings_readable', $complete);
		if ($live && $live->{ok}) {
			$request->addResultLoop('sub_loop', $i, 'connected', 1);
			$request->addResultLoop('sub_loop', $i, 'model', $live->{model}) if $live->{model};
			$request->addResultLoop('sub_loop', $i, 'sku', $live->{sku}) if $live->{sku};
			$request->addResultLoop('sub_loop', $i, 'manufacturer', $live->{manufacturer}) if $live->{manufacturer};
			$request->addResultLoop('sub_loop', $i, 'gap_name', $live->{gap_name}) if $live->{gap_name};
			$request->addResultLoop('sub_loop', $i, 'connect_s', $live->{connect_s} + 0) if defined $live->{connect_s};
			$request->addResultLoop('sub_loop', $i, 'bridge', 'pi-ble');
		} else {
			$request->addResultLoop('sub_loop', $i, 'connected', ($live && $live->{connected}) ? 1 : 0);
			$request->addResultLoop('sub_loop', $i, 'bridge', 'pi-ble');
			if ($live && $live->{error} && $live->{error} ne 'pending') {
				$request->addResultLoop('sub_loop', $i, 'bridge_error', $live->{error});
			}
		}
		$i++;
	}
	$request->addResult('count', $i);
	$request->addResult('ranges', {
		level   => { min => $SUB_FIELDS{level}{min},   max => $SUB_FIELDS{level}{max} },
		phase   => { min => $SUB_FIELDS{phase}{min},   max => $SUB_FIELDS{phase}{max} },
		lowpass => { min => $SUB_FIELDS{lowpass}{min}, max => $SUB_FIELDS{lowpass}{max} },
		mode     => [qw(music movie night)],
		polarity => [qw(normal inverted)],
	});
	$request->setStatusDone();
}

# Run the Pi BLE helper (python3.11 + bleak) with a JSON reply.
sub _sub_ble_bin {
	my $pm = $INC{'Plugins/Bluetooth/Plugin.pm'} || '';
	$pm =~ s/Plugin\.pm$/sub-ble.py/;
	return $pm;
}

# Copy the keys the sub actually answered. A partial read does not replace the missing ones.
sub _merge_sub_read {
	my ($device_id, $settings, $live) = @_;
	return unless $live && $live->{ok} && ref $live->{settings} eq 'HASH';
	my $got = $live->{settings};
	my $stored = $prefs->get('sub_settings') || {};
	$stored = {} unless ref $stored eq 'HASH';
	my $row = $stored->{$device_id} || {};
	$row = {} unless ref $row eq 'HASH';
	my $changed = 0;
	for my $key (qw(mode level phase polarity lowpass)) {
		next unless exists $got->{$key};
		my $value = _accept_setting($key, $got->{$key});
		next unless defined $value;
		$row->{$key} = $value;
		$settings->{$key} = $value;
		$changed = 1;
	}
	if ($changed) {
		$stored->{$device_id} = $row;
		$prefs->set('sub_settings', $stored);
	}
}

use constant SUB_CACHE_SECS => 180;

my $write_timer = {};
my %write_pending;

sub _ble_tag {
	my ($cmd, $mac, $setting) = @_;
	$setting = '' unless defined $setting;
	my $tag = join('-', $cmd, uc($mac || ''), $setting);
	$tag =~ s/[^0-9A-Za-z._-]/_/g;
	return $tag;
}

sub _ble_paths {
	my ($cmd, $mac, $setting) = @_;
	my $base = '/tmp/lyrion-sub-ble-' . _ble_tag($cmd, $mac, $setting);
	return ($base . '.json', $base . '.json.next');
}

sub _ble_prog_path {
	my ($mac) = @_;
	return '/tmp/lyrion-sub-ble-prog-' . uc($mac || '') . '.json';
}

# A read is complete only when the sub answered all five panel fields.
sub _sub_read_complete {
	my ($live) = @_;
	return 0 unless $live && ref $live eq 'HASH' && $live->{ok} && $live->{complete};
	my $missing = $live->{missing};
	return 0 if ref $missing eq 'ARRAY' && @$missing;
	my $settings = $live->{settings};
	return 0 unless ref $settings eq 'HASH';
	for my $key (qw(mode level phase polarity lowpass)) {
		return 0 unless exists $settings->{$key};
	}
	return 1;
}

sub _ble_file_age {
	my ($path) = @_;
	return undef unless $path && -f $path;
	return time() - (stat $path)[9];
}

sub _read_ble_json {
	my ($path) = @_;
	return unless $path && -f $path;
	open my $fh, '<', $path or return;
	local $/;
	my $out = <$fh> // '';
	close $fh;
	$out =~ s/^\s+|\s+$//g;
	return if $out eq '';
	my $json = eval { decode_json($out) };
	if (!$json && $out =~ /({.*})/s) {
		$json = eval { decode_json($1) };
	}
	return $json if ref $json eq 'HASH';
	return;
}

# Start the helper and return at once. The JSON lands in a file.
sub _spawn_ble {
	my ($cmd, $mac, $setting, $value) = @_;
	my $bin = _sub_ble_bin();
	return 0 if !$bin || !-f $bin;
	my ($dest, $next) = _ble_paths($cmd, $mac, $setting);
	my $pending = _ble_file_age($next);
	return 0 if defined $pending && $pending < 45;
	my $timeout = ($cmd eq 'read' || $cmd eq 'write') ? 40 : 22;
	my $args = $cmd . ' ' . $mac;
	if ($cmd eq 'write') {
		$args .= ' ' . $setting . ' ' . $value;
		unlink $dest;
	}
	unlink _ble_prog_path($mac) if $cmd eq 'read';
	unlink $next;
	system(qq{setsid sh -c '/usr/bin/timeout $timeout /usr/local/bin/python3.11 "$bin" $args > "$next" 2>>/tmp/lyrion-sub-ble-spawn.log; mv -f "$next" "$dest"' </dev/null >/dev/null 2>&1 &});
	$log->info("sub ble async cmd=$cmd mac=$mac");
	return 1;
}

# Never waits. A fresh file is returned; otherwise a read is started beside Lyrion.
sub _sub_ble_cmd {
	my ($cmd, $mac, $setting, $value) = @_;
	$mac = uc($mac || '');
	$mac =~ s/[^0-9A-F:]//g;
	return { ok => 0, error => 'missing_mac' } if $mac eq '';
	my $bin = _sub_ble_bin();
	if (!$bin || !-f $bin) {
		return { ok => 0, error => 'missing_helper' };
	}
	$cmd =~ s/[^a-z]//g;
	return { ok => 0, error => 'unknown_cmd' } if $cmd !~ /^(hold|release|status|read|write)$/;
	$setting = '' unless defined $setting;
	$value = '' unless defined $value;
	if ($cmd eq 'write') {
		$setting =~ s/[^a-z]//g;
		$value =~ s/^\s+|\s+$//g;
		return { ok => 0, error => 'bad_setting' } if $setting eq '' || ($value !~ /^-?\d+$/ && $value !~ /^[a-z]+$/);
	}
	my ($dest, $next) = _ble_paths($cmd, $mac, $setting);
	if ($cmd eq 'write') {
		_spawn_ble($cmd, $mac, $setting, $value);
		return { ok => 0, pending => 1, error => 'pending' };
	}
	my $have = _read_ble_json($dest);
	my $age = _ble_file_age($dest);
	my $inflight = _ble_file_age($next);
	if (defined $age && $age < SUB_CACHE_SECS && _sub_read_complete($have)) {
		return $have;
	}
	# The helper finished without every field. Keep that answer and do not reopen the link.
	if ($have && $have->{ok} && defined $age && $age < SUB_CACHE_SECS && (!defined $inflight || $inflight >= 45)) {
		$have->{pending} = 0;
		return $have;
	}
	if ($have && !$have->{ok} && defined $age && $age < 20 && (!defined $inflight || $inflight >= 45)) {
		return $have;
	}
	my $started = 0;
	if (!defined $inflight || $inflight >= 45) {
		$started = _spawn_ble($cmd, $mac, $setting, $value);
	}
	my $prog = _read_ble_json(_ble_prog_path($mac));
	if ($prog && $prog->{ok} && ref $prog->{settings} eq 'HASH') {
		$prog->{pending} = _sub_read_complete($prog) ? 0 : 1;
		return $prog;
	}
	if ($started || (defined $inflight && $inflight < 45)) {
		return { ok => 0, pending => 1, error => 'pending' };
	}
	return { ok => 0, pending => 1, error => 'pending' };
}

sub _arm_write_harvest {
	my ($device_id, $mac, $setting) = @_;
	return unless $device_id && $mac && $setting;
	$write_pending{"$device_id|$setting"} = {
		device_id => $device_id,
		mac       => uc($mac),
		setting   => $setting,
		started   => time(),
	};
	Slim::Utils::Timers::killTimers($write_timer, \&_harvest_writes);
	Slim::Utils::Timers::setTimer($write_timer, time() + 2, \&_harvest_writes);
}

# Store a sub value only after the helper file echoes it. This timer does not read BLE.
sub _harvest_writes {
	my $again = 0;
	for my $key (keys %write_pending) {
		my $job = $write_pending{$key} || next;
		my ($dest) = _ble_paths('write', $job->{mac}, $job->{setting});
		my $mtime = -f $dest ? (stat $dest)[9] : 0;
		if ($mtime && $mtime >= $job->{started}) {
			delete $write_pending{$key};
			my $live = _read_ble_json($dest);
			my $confirmed = ($live && $live->{ok}) ? _accept_setting($job->{setting}, $live->{value}) : undef;
			if (defined $confirmed) {
				_store_sub_setting($job->{device_id}, $job->{setting}, $confirmed);
				_cache_sub_value($job->{mac}, $job->{setting}, $confirmed);
				$log->info('sub wrote name=' . $job->{device_id} . ' setting=' . $job->{setting} . ' value=' . $confirmed);
			} else {
				$log->warn('sub write failed name=' . $job->{device_id} . ' setting=' . $job->{setting} . ' error=' . (($live && $live->{error}) || 'no_readback'));
			}
			next;
		}
		if (time() - $job->{started} > 45) {
			delete $write_pending{$key};
			$log->warn('sub write failed name=' . $job->{device_id} . ' setting=' . $job->{setting} . ' error=timeout');
			next;
		}
		$again = 1;
	}
	Slim::Utils::Timers::setTimer($write_timer, time() + 2, \&_harvest_writes) if $again;
}

sub _sub_ble_hold {
	my ($mac) = @_;
	return _sub_ble_cmd('hold', $mac);
}

sub _sub_ble_release {
	my ($mac) = @_;
	return _sub_ble_cmd('release', $mac);
}

# Close the Pi BLE session to every known sub. Menu dismiss uses this.
# ["bluetooth","sub","close"]
sub _cmdSubClose {
	my $request = shift;
	my $state = state();
	my $n = 0;
	for my $device (@{ $state->{devices} || [] }) {
		next unless ($device->{role} || '') eq 'subwoofer';
		_sub_ble_release($device->{address} || $device->{id});
		$n++;
	}
	$request->addResult('ok', 1);
	$request->addResult('count', $n);
	$request->setStatusDone();
}

# ["bluetooth","sub","set",<id>,<setting>,<value>]
sub _cmdSubSet {
	my $request = shift;
	my $id = $request->getParam('_id');
	my $setting = $request->getParam('_setting');
	my $value = $request->getParam('_value');
	if (!defined $id || $id eq '' || !defined $setting || $setting eq '' || !defined $value) {
		$request->setStatusBadParams();
		return;
	}
	my $device = _device_by_id(state(), $id);
	if (!$device || ($device->{role} || '') ne 'subwoofer') {
		$request->addResult('ok', 0);
		$request->addResult('error', 'unknown_device');
		$request->setStatusDone();
		return;
	}
	my $result = apply_sub_setting({ device => $device->{id}, setting => $setting, value => $value });
	$request->addResult('ok', $result->{ok} ? 1 : 0);
	$request->addResult('sent', $result->{sent} ? 1 : 0);
	$request->addResult('error', $result->{error}) if $result->{error};
	if ($result->{ok}) {
		my $settings = sub_settings_for($device->{id});
		_cache_sub_value($device->{address} || $device->{id}, $setting, $settings->{$setting});
		$request->addResult('value', $settings->{$setting});
	}
	$request->setStatusDone();
}

# Extras menu. Reads the registry only: no scan, no bluetoothctl, no sub read.
sub _extrasFeed {
	my ($client, $callback) = @_;
	my $player_id = ($client && $client->can('id')) ? $client->id : '';
	my $items = _extrasItems($player_id);
	$callback->({ items => $items });
}

sub _extrasItems {
	my ($player_id) = @_;
	my $state = state();
	my %names;
	for my $player (@{ players() }) {
		$names{lc $player->{id}} = $player->{name};
	}
	my $cards = Plugins::Bluetooth::Registry::cards($state, \%names);
	_mark_active($cards, $player_id);
	my $menu = Plugins::Bluetooth::Registry::player_menu($cards, $player_id);
	my @items;
	for my $row (@{ $menu->{play} || [] }) {
		my $name = $row->{name};
		$name .= ' — ' . Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_NOW_PLAYING') if $row->{active};
		my $id = $row->{id};
		my $for = $player_id;
		push @items, {
			name => $name,
			type => 'text',
			url  => sub {
				my ($cb_client, $cb) = @_;
				_extrasPlay($cb_client, $for, $id, $cb);
			},
		};
	}
	my @settings;
	for my $row (@{ $menu->{settings} || [] }) {
		push @settings, @{ _extrasSettingItems($row) };
	}
	if (@settings) {
		push @items, {
			name  => Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_PLAYER_SETTINGS'),
			items => \@settings,
		};
	}
	if (!@items) {
		push @items, {
			name => Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_EXTRAS_EMPTY'),
			type => 'text',
		};
	}
	return \@items;
}

sub _extrasPlay {
	my ($client, $player_id, $id, $callback) = @_;
	my $player = $client;
	if ((!$player || !$player->can('id')) && $player_id) {
		$player = eval { Slim::Player::Client::getClient($player_id) };
	}
	my $text = Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_EXTRAS_EMPTY');
	if ($player && $player->can('id')) {
		my $request = eval {
			Slim::Control::Request::executeRequest($player, ['bluetooth', 'input', 'use', $id]);
		};
		if ($request && !$request->isStatusError) {
			$text = Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_NOW_PLAYING');
		}
		else {
			$text = Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_ERR');
		}
	}
	$callback->({ items => [{ name => $text, type => 'text' }] });
}

sub _extrasSettingItems {
	my ($row) = @_;
	my $id = $row->{id};
	my $player_id = $row->{player_id};
	my $drift = $row->{drift_ms} || 0;
	my @items = ({
		name => ($row->{name} || $id) . ' — ' . $drift . ' ms',
		type => 'text',
	});
	for my $delta (-10, 10) {
		my $step = $delta;
		my $label = $step < 0
			? Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_DRIFT_DOWN')
			: Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_DRIFT_UP');
		push @items, {
			name => ($row->{name} || $id) . ' — ' . $label,
			type => 'text',
			url  => sub {
				my ($cb_client, $cb) = @_;
				_extrasDrift($id, $player_id, $step, $cb);
			},
		};
	}
	if (($row->{role} || '') eq 'subwoofer') {
		push @items, @{ _extrasSubItems($row) };
	}
	return \@items;
}

sub _extrasDrift {
	my ($id, $player_id, $delta, $callback) = @_;
	my $state = state();
	my $current = 0;
	for my $link (@{ $state->{links} || [] }) {
		next unless lc($link->{device_id} || '') eq lc($id || '');
		next unless lc($link->{player_id} || '') eq lc($player_id || '');
		$current = $link->{drift_ms} || 0;
		last;
	}
	my $result = apply_form({
		bt_action => 'drift',
		bt_id     => $id,
		bt_player => $player_id,
		bt_drift  => $current + $delta,
	});
	my $text = $result->{ok}
		? Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SAVED')
		: error_text($result->{error});
	$callback->({ items => [{ name => $text, type => 'text' }] });
}

sub _extrasSubItems {
	my ($row) = @_;
	my $id = $row->{id};
	my $settings = sub_settings_for($id);
	my @items;
	push @items, {
		name => Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SUB_MODE') . ' — ' . ($settings->{mode} || ''),
		type => 'text',
	};
	for my $mode (qw(music movie night)) {
		my $value = $mode;
		push @items, {
			name => Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SUB_MODE') . ' — ' . $value,
			type => 'text',
			url  => sub {
				my ($cb_client, $cb) = @_;
				_extrasSub($id, 'mode', $value, $cb);
			},
		};
	}
	push @items, {
		name => Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SUB_POLARITY') . ' — ' . ($settings->{polarity} || ''),
		type => 'text',
	};
	for my $polarity (qw(normal inverted)) {
		my $value = $polarity;
		push @items, {
			name => Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SUB_POLARITY') . ' — ' . $value,
			type => 'text',
			url  => sub {
				my ($cb_client, $cb) = @_;
				_extrasSub($id, 'polarity', $value, $cb);
			},
		};
	}
	my $level = $settings->{level};
	$level = 0 unless defined $level;
	push @items, {
		name => Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SUB_LEVEL') . ' — ' . $level,
		type => 'text',
	};
	for my $delta (-1, 1) {
		my $next = $level + $delta;
		next if $next < $SUB_FIELDS{level}{min} || $next > $SUB_FIELDS{level}{max};
		push @items, {
			name => Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SUB_LEVEL') . ' ' . ($delta > 0 ? '+1' : '−1'),
			type => 'text',
			url  => sub {
				my ($cb_client, $cb) = @_;
				_extrasSub($id, 'level', $next, $cb);
			},
		};
	}
	return \@items;
}

sub _extrasSub {
	my ($id, $setting, $value, $callback) = @_;
	my $result = apply_sub_setting({ device => $id, setting => $setting, value => $value });
	my $text = ($result->{ok})
		? Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SAVED')
		: error_text($result->{error});
	$callback->({ items => [{ name => $text, type => 'text' }] });
}

sub _menu {
	my $request = shift;
	$request->setStatusProcessing();
	my $view = Plugins::Bluetooth::Registry::view(state());
	my $i = 0;
	if (!@{ $view->{devices} }) {
		$request->addResultLoop('item_loop', 0, 'text', Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_EMPTY'));
		$request->addResult('count', 1);
		$request->setStatusDone();
		return;
	}
	for my $row (@{ $view->{devices} }) {
		my @mine = grep { $_->{device_id} eq $row->{id} } @{ $view->{links} };
		my $player = @mine ? $mine[0]{player_id} : Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_UNLINKED');
		my $text = $row->{name} . ' — ' . $player;
		if (@mine && defined $mine[0]{delay_ms}) {
			$text .= ' — ' . $mine[0]{drift_ms} . ' ms';
		}
		$request->addResultLoop('item_loop', $i, 'text', $text);
		$i++;
	}
	$request->addResult('count', $i);
	$request->setStatusDone();
}

sub error_text {
	my ($error) = @_;
	return _notice($error);
}

sub _trace {
	my ($action, $result) = @_;
	my $device = $result->{device} || {};
	my $link = $result->{link} || {};
	my $bridge = $result->{bridge} || {};
	$log->info(join(' ',
		"action=$action",
		'id=' . ($device->{id} || $link->{device_id} || $bridge->{id} || ''),
		'name=' . ($device->{name} || $bridge->{name} || ''),
		'role=' . ($device->{role} || ''),
		'address=' . ($device->{address} || ''),
		'profile=' . ($device->{profile} || ''),
		'bridge=' . ($device->{bridge_id} || $bridge->{id} || ''),
		'host=' . ($bridge->{host} || ''),
		'port=' . ($bridge->{port} || ''),
		'player=' . ($link->{player_id} || ''),
		'drift=' . (defined $link->{drift_ms} ? $link->{drift_ms} : ''),
		'sync=' . ($device->{bridge_sync} || ''),
	));
}

my $scan_timer = {};
my $link_watch = {};
my $endpoint_watch = {};
my $endpoint_restart = {};
my %endpoint_spawn_at;
my %endpoint_stop_at;
my %endpoint_link_at;
my %connect_issued_at;
my %pair_requested;
my $scan_until = 0;
my %sub_cache;

use constant SCAN_IDLE_SECS => 25;
use constant SCAN_EVERY_SECS => 8;
use constant LINK_EVERY_SECS => 180;
use constant ENDPOINT_EVERY_SECS => 5;
use constant REPAIR_LOCK_SECS => 180;
use constant REMOVED_KEEP_SECS => 180;

# The Fire TV capture uses the same adapter. While it plays, nothing else may scan or connect.
sub _bluetooth_input_playing {
	return 0 unless Slim::Player::Client->can('clients');
	for my $client (Slim::Player::Client::clients()) {
		next unless $client;
		my $mode = eval { Slim::Player::Source::playmode($client) } || '';
		next unless $mode eq 'play';
		my $url = '';
		my $song = eval { $client->playingSong() };
		if ($song && $song->can('currentTrack')) {
			my $track = $song->currentTrack();
			$url = $track->url if $track && $track->can('url');
		}
		return 1 if defined $url && $url =~ /^(?:btin|wavin):/i;
	}
	return 0;
}

# The Material dialog polls bluetooth page every 8 s while its list is open, and stops when it closes.
sub _note_bluetooth_menu {
	return if _bluetooth_input_playing();
	my $continue = $scan_until && time() < $scan_until;
	$scan_until = time() + SCAN_IDLE_SECS;
	launch_paired();
	return if $continue;
	Slim::Utils::Timers::killTimers($scan_timer, \&_scan_tick);
	Slim::Utils::Timers::setTimer($scan_timer, time() + 1, \&_scan_tick);
	$log->info('bluetooth menu scan armed');
}

sub _scan_tick {
	if (!$scan_until || time() >= $scan_until || _bluetooth_input_playing()) {
		_stop_le_scan();
		$log->info('bluetooth menu scan stopped');
		return;
	}
	launch_scan();
	Slim::Utils::Timers::setTimer($scan_timer, time() + SCAN_EVERY_SECS, \&_scan_tick);
}

sub _stop_le_scan {
	$scan_until = 0;
	Slim::Utils::Timers::killTimers($scan_timer, \&_scan_tick);
	return unless opendir(my $dh, '/proc');
	while (my $pid = readdir $dh) {
		next unless $pid =~ /^\d+$/ && $pid > 1;
		open my $fh, '<', "/proc/$pid/cmdline" or next;
		local $/;
		my $cmd = <$fh> // '';
		close $fh;
		next unless $cmd =~ /lyrion-bt-scan\.next/;
		kill 'TERM', -$pid;
		kill 'TERM', $pid;
	}
	closedir $dh;
}

my $meta_watch = {};
my $meta_raw = '';

sub _meta_bin {
	my $path = $INC{'Plugins/Bluetooth/Plugin.pm'} || '';
	$path =~ s/Plugin\.pm$/bt-meta.py/;
	return $path;
}

sub _read_pid {
	my ($path) = @_;
	open my $fh, '<', $path or return 0;
	my $pid = <$fh> // '';
	close $fh;
	return ($pid =~ /(\d+)/) ? $1 : 0;
}

sub _pid_alive {
	my ($pid) = @_;
	return $pid && kill(0, $pid) ? 1 : 0;
}

sub _keys_bin {
	my $path = $INC{'Plugins/Bluetooth/Plugin.pm'} || '';
	$path =~ s/Plugin\.pm$/bt-keys.py/;
	return $path;
}

sub _start_keys_watcher {
	my $bin = _keys_bin();
	return unless $bin && -f $bin;
	my $pid = _read_pid('/tmp/lyrion-bt-keys.pid');
	return if _pid_alive($pid);
	system(qq{setsid "$bin" </dev/null >>/tmp/lyrion-bt-keys.log 2>&1 &});
	$log->info('keys watcher started');
}

sub _stop_keys_watcher {
	my $pid = _read_pid('/tmp/lyrion-bt-keys.pid');
	return unless $pid;
	kill 'TERM', $pid;
}

sub _voice_bin {
	my $path = $INC{'Plugins/Bluetooth/Plugin.pm'} || '';
	$path =~ s/Plugin\.pm$/bt-voice.py/;
	return $path;
}

sub _voice_flag {
	my ($value) = @_;
	return 0 unless defined $value && $value ne '' && $value ne '0';
	return 1;
}

# The page may turn voice on or off. The token is stored only when the field
# is not empty, and the value is not logged. The helper is started only while
# voice is on, and stopped from its pidfile alone.
sub save_voice {
	my ($fields) = @_;
	$fields ||= {};
	my $current = {
		voice_enabled => $prefs->get('voice_enabled') ? 1 : 0,
		voice_url     => $prefs->get('voice_url') || '',
		voice_token   => $prefs->get('voice_token') || '',
	};
	my $result = Plugins::Bluetooth::Registry::save_voice($current, {
		voice_enabled => _voice_flag($fields->{bt_voice_enabled}),
		voice_url     => $fields->{bt_voice_url},
		voice_token   => $fields->{bt_voice_token},
		clear_token   => _voice_flag($fields->{bt_voice_clear}),
	});
	return $result unless $result->{ok};
	my $stored = $result->{stored};
	$prefs->set('voice_enabled', $stored->{voice_enabled});
	$prefs->set('voice_url', $stored->{voice_url});
	$prefs->set('voice_token', $stored->{voice_token});
	_sync_voice();
	my $voice = $result->{voice};
	$log->info('voice enabled=' . $voice->{voice_enabled}
		. ' url=' . $voice->{voice_url}
		. ' has_token=' . $voice->{has_token});
	return { ok => 1, voice => $voice };
}

sub _write_private {
	my ($path, $data) = @_;
	my $tmp = $path . '.tmp';
	my $mask = umask 0077;
	my $ok = 0;
	if (open my $fh, '>', $tmp) {
		binmode $fh;
		print {$fh} $data;
		close $fh;
		chmod 0600, $tmp;
		$ok = rename($tmp, $path) ? 1 : 0;
		chmod 0600, $path if $ok;
	}
	umask $mask;
	unlink $tmp if !$ok && -e $tmp;
	return $ok;
}

sub _write_voice_files {
	my $stored = {
		voice_enabled => $prefs->get('voice_enabled') ? 1 : 0,
		voice_url     => $prefs->get('voice_url') || '',
		voice_token   => $prefs->get('voice_token') || '',
	};
	my $config = Plugins::Bluetooth::Registry::voice_config($stored, state());
	my $wrote = _write_private('/tmp/lyrion-bt-voice.json', encode_json($config));
	my $token = $stored->{voice_token};
	if (!defined $token || $token eq '') {
		unlink '/tmp/lyrion-bt-voice.token';
	}
	else {
		$wrote = _write_private('/tmp/lyrion-bt-voice.token', $token) && $wrote;
	}
	$log->warn('voice files not written') unless $wrote;
	return $wrote;
}

sub _sync_voice {
	my $enabled = $prefs->get('voice_enabled') ? 1 : 0;
	if (!$enabled) {
		_stop_voice_helper();
		unlink '/tmp/lyrion-bt-voice.token';
		unlink '/tmp/lyrion-bt-voice.json';
		return;
	}
	_write_voice_files();
	_start_voice_helper();
}

sub _start_voice_helper {
	my $bin = _voice_bin();
	if (!$bin || !-f $bin) {
		$log->warn('voice helper missing');
		return;
	}
	my $pid = _read_pid('/tmp/lyrion-bt-voice.pid');
	return if _pid_alive($pid);
	system(qq{setsid "$bin" </dev/null >>/tmp/lyrion-bt-voice.log 2>&1 &});
	$log->info('voice watcher started');
}

sub _stop_voice_helper {
	my $pid = _read_pid('/tmp/lyrion-bt-voice.pid');
	return unless _pid_alive($pid);
	kill 'TERM', $pid;
	$log->info('voice watcher stopped');
}

sub _start_meta_watcher {
	my $bin = _meta_bin();
	return unless $bin && -f $bin;
	my $pid = _read_pid('/tmp/lyrion-bt-meta.pid');
	return if _pid_alive($pid);
	system(qq{setsid "$bin" </dev/null >>/tmp/lyrion-bt-meta.log 2>&1 &});
	$log->info('meta watcher started');
}

sub _stop_meta_watcher {
	my $pid = _read_pid('/tmp/lyrion-bt-meta.pid');
	return unless $pid;
	kill 'TERM', $pid;
}

sub _arm_meta_poll {
	Slim::Utils::Timers::killTimers($meta_watch, \&_meta_poll);
	Slim::Utils::Timers::setTimer($meta_watch, time() + 1, \&_meta_poll);
}

# Copy the latest AVRCP track onto every player that is on that Bluetooth input.
# A missing or empty title leaves the current name in place.
sub _meta_poll {
	_arm_meta_poll();
	my $path = '/tmp/lyrion-bt-meta.json';
	return unless -f $path;
	open my $fh, '<:utf8', $path or return;
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	return if $raw eq $meta_raw;
	$meta_raw = $raw;
	my $data = eval { decode_json($raw || '') };
	return unless ref $data eq 'HASH';
	return unless Slim::Player::Client->can('clients');
	for my $client (Slim::Player::Client::clients()) {
		next unless $client;
		my $url = _playlist_url($client);
		my $mac = uc(_bluealsa_mac_from_url($url) || '');
		next unless $mac && ref $data->{$mac} eq 'HASH';
		my $row = $data->{$mac};
		my $duration = int(($row->{duration_ms} || 0) / 1000);
		my $changed = Plugins::Bluetooth::BTIN->remember($mac, {
			title    => $row->{title} || '',
			artist   => $row->{artist} || '',
			album    => $row->{album} || '',
			duration => $duration,
		});
		my $master = eval { $client->master } || $client;
		my $song = eval { $master->playingSong } || eval { $master->streamingSong };
		# Displayed time is startOffset plus elapsed. Move only the displayed
		# position. The Bluetooth audio itself is not seeked.
		_align_position($master, $song, $row->{position_ms});
		_apply_volume($client, $mac, $row->{volume});
		next unless $changed;
		eval { Slim::Music::Info::setCurrentTitle($url, $row->{title}, $master) };
		$song->duration($duration) if $song && $duration && eval { $song->can('duration') };
		eval { $master->currentPlaylistUpdateTime(Time::HiRes::time()) };
		Slim::Control::Request::notifyFromArray($master, ['newmetadata']);
		$log->info('meta title=' . ($row->{title} || '') . ' artist=' . ($row->{artist} || '') . ' player=' . ($master->id || ''));
	}
}

my %volume_sent;

sub _apply_volume {
	my ($master, $mac, $volume) = @_;
	return unless defined $volume && $volume =~ /^\d+$/ && $master && $mac;
	$volume = int($volume);
	return if $volume < 0 || $volume > 100;
	my $current = eval { $master->volume };
	return unless defined $current && abs($current - $volume) >= 2;
	$volume_sent{$mac} = [time(), $volume];
	eval { $master->execute(['mixer', 'volume', $volume]) };
}

sub _write_volume_want {
	my ($mac, $volume) = @_;
	my $raw = encode_json({ address => uc($mac), volume => int($volume) });
	my $next = '/tmp/lyrion-bt-volume-want.json.next';
	open my $fh, '>:utf8', $next or return;
	print $fh $raw;
	close $fh;
	rename $next, '/tmp/lyrion-bt-volume-want.json';
}

sub _onMixerVolume {
	my $request = shift;
	return unless $request && eval { $request->isCommand([['mixer'], ['volume']]) };
	my $client = $request->client || return;
	my $url = _playlist_url($client);
	my $mac = uc(_bluealsa_mac_from_url($url) || '');
	return unless $mac;
	my $volume = $request->getParam('_newvalue');
	$volume = eval { $client->volume } unless defined $volume && $volume =~ /^\d+$/;
	return unless defined $volume && $volume =~ /^\d+$/;
	my $sent = $volume_sent{$mac};
	return if $sent && abs($sent->[1] - $volume) < 2 && time() - $sent->[0] < 3;
	_write_volume_want($mac, int($volume));
}

sub _align_position {
	my ($master, $song, $position_ms) = @_;
	return unless $song && defined $position_ms && $position_ms =~ /^\d+$/;
	my $position = int($position_ms / 1000);
	return if $position <= 0;
	return unless eval { $song->can('startOffset') } && eval { $master->can('songElapsedSeconds') };
	my $elapsed = $master->songElapsedSeconds || 0;
	my $shown = ($song->startOffset || 0) + $elapsed;
	return if abs($shown - $position) <= 2;
	$song->startOffset($position - $elapsed);
}

sub _arm_link_watch {
	Slim::Utils::Timers::killTimers($link_watch, \&_link_watch);
	Slim::Utils::Timers::setTimer($link_watch, time() + LINK_EVERY_SECS, \&_link_watch);
}

# Connection only, in another process. No LE scan and no wait on this thread.
sub _link_watch {
	_arm_link_watch();
	return if _bluetooth_input_playing();
	return if $scan_until && time() < $scan_until;
	my $state = state();
	for my $device (@{ $state->{devices} || [] }) {
		next unless $device && ($device->{role} || '') eq 'subwoofer';
		next unless _is_anthem_sub($device);
		my $mac = uc($device->{address} || $device->{id} || '');
		next unless $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
		my $next = "/tmp/lyrion-sub-link-$mac.next";
		my $age = -f $next ? time() - (stat $next)[9] : undef;
		next if defined $age && $age < 30;
		system(qq{setsid sh -c 'bluetoothctl --timeout 2 info $mac > "$next" 2>/dev/null; mv -f "$next" "/tmp/lyrion-sub-link-$mac.txt"' </dev/null >/dev/null 2>&1 &});
		$log->info("sub link check mac=$mac");
	}
}

# Full GATT read when the sub menu opens and the last complete answer is older than a few minutes.
# A partial answer is returned at once and is not cached. While the Bluetooth input plays,
# return the remembered answer and do not touch the adapter.
sub _sub_live_for {
	my ($device) = @_;
	my $mac = uc($device->{address} || $device->{id} || '');
	my $slot = $sub_cache{$mac};
	my $fresh = $slot && _sub_read_complete($slot->{live}) && (time() - $slot->{at}) < SUB_CACHE_SECS;
	if ($fresh) {
		$log->info('sub cache hit mac=' . $mac . ' age=' . (time() - $slot->{at}));
		return $slot->{live};
	}
	if (_bluetooth_input_playing()) {
		$log->info("sub read skipped, bluetooth input playing mac=$mac");
		return ($slot && ref $slot->{live} eq 'HASH') ? $slot->{live} : undef;
	}
	my $live = _sub_ble_cmd('read', $mac);
	if (_sub_read_complete($live)) {
		$sub_cache{$mac} = { at => time(), live => $live };
		return $live;
	}
	# Pending, a finished partial, or an error. Only a complete read is cached.
	return $live if $live;
	if ($slot && ref $slot->{live} eq 'HASH') {
		my %copy = %{ $slot->{live} };
		$copy{pending} = 1;
		$copy{complete} = 0;
		$copy{settings_readable} = 0;
		return \%copy;
	}
	return;
}

sub _cache_sub_value {
	my ($mac, $setting, $value) = @_;
	$mac = uc($mac || '');
	my $slot = $sub_cache{$mac};
	return unless $slot && ref $slot->{live} eq 'HASH';
	$slot->{live}{settings} = {} unless ref $slot->{live}{settings} eq 'HASH';
	$slot->{live}{settings}{$setting} = $value;
	$slot->{at} = time();
}

sub _scan_age {
	my $path = '/tmp/lyrion-bt-scan.txt';
	return undef unless -f $path;
	return time - (stat $path)[9];
}

sub launch_scan {
	return 0 if _bluetooth_input_playing();
	my $next = '/tmp/lyrion-bt-scan.next';
	if (-f $next) {
		my $pending = time - (stat $next)[9];
		return 0 if $pending < 15;
	}
	my $age = _scan_age();
	return 0 if defined $age && $age < 12;
	# The finished scan stays readable. A new pass lands beside it and replaces it only if a device was seen.
	system(q{setsid sh -c 'bluetoothctl --timeout 8 scan le > /tmp/lyrion-bt-scan.next 2>&1; grep -q "Device " /tmp/lyrion-bt-scan.next && mv -f /tmp/lyrion-bt-scan.next /tmp/lyrion-bt-scan.txt' </dev/null >/dev/null 2>&1 &});
	$log->info('scan le started');
	return 1;
}

sub refresh_subs {
	my $text = '';
	if (open my $fh, '<', '/tmp/lyrion-bt-scan.txt') {
		local $/;
		$text = <$fh> // '';
		close $fh;
	}
	my $rows = Plugins::Bluetooth::Registry::rows_from_scan($text);
	my $state = state();
	my %have;
	for my $device (@{ $state->{devices} || [] }) {
		$have{uc $device->{address}} = 1 if $device->{address};
		$have{uc $device->{id}} = 1 if $device->{id};
	}
	my %named = map { $_->{address} => 1 } grep { ($_->{role} || '') eq 'subwoofer' } @$rows;
	# bluetoothctl info runs in another process. Skip it while the Salon input owns the adapter.
	if (!_bluetooth_input_playing()) {
		my $lookups = 0;
		for my $mac (@{ Plugins::Bluetooth::Registry::macs_from_scan($text) }) {
			next if $named{$mac} || $have{$mac};
			next unless $mac =~ /^(?:60:EF:AB|08:EB:ED)/;
			last if ++$lookups > 2;
			my $ident = _sub_identity($mac);
			if ($ident) {
				push @$rows, $ident;
			} elsif (!$seen_logged{"miss:$mac"}) {
				$seen_logged{"miss:$mac"} = 1;
				$log->info("sub unnamed address=$mac");
			}
		}
	}
	my $added = Plugins::Bluetooth::Registry::adopt_subs($state, $rows);
	if (@$added) {
		commit($state);
		for my $row (@$added) {
			$log->info("sub name=$row->{name} raw=$row->{raw} address=$row->{address} profile=$row->{profile}");
		}
	}
	refresh_paired();
	return scalar @$added;
}

sub refresh_paired {
	my $text = '';
	if (open my $fh, '<', '/tmp/lyrion-bt-paired.txt') {
		local $/;
		$text = <$fh> // '';
		close $fh;
	}
	# Never call bluetoothctl here. A stale file just means the next menu open refreshes it.
	return 0 if $text !~ /Device [0-9A-Fa-f:]{17}/;
	my $rows = Plugins::Bluetooth::Registry::rows_from_paired($text);
	my $state = state();
	my $added = Plugins::Bluetooth::Registry::adopt_paired($state, $rows, _removed_skip());
	if (@$added) {
		commit($state);
		for my $row (@$added) {
			$log->info("paired name=$row->{name} role=$row->{role} address=$row->{address} profile=$row->{profile}");
		}
	}
	return scalar @$added;
}

sub launch_paired {
	return 0 if _bluetooth_input_playing();
	my $path = '/tmp/lyrion-bt-paired.txt';
	my $age = -f $path ? time - (stat $path)[9] : undef;
	return 0 if defined $age && $age < 15;
	system(q{setsid sh -c 'bluetoothctl --timeout 2 devices Paired > /tmp/lyrion-bt-paired.next 2>&1; grep -q "Device " /tmp/lyrion-bt-paired.next && mv -f /tmp/lyrion-bt-paired.next /tmp/lyrion-bt-paired.txt' </dev/null >/dev/null 2>&1 &});
	return 1;
}

# bluetoothctl info reads the BlueZ cache. It runs beside Lyrion; this thread only reads the file.
sub _sub_identity {
	my ($mac) = @_;
	return unless $mac && $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
	my $dest = "/tmp/lyrion-bt-ident-$mac.txt";
	my $next = $dest . '.next';
	my $age = -f $dest ? time() - (stat $dest)[9] : undef;
	my $pending = -f $next ? time() - (stat $next)[9] : undef;
	if ((!defined $age || $age > 120) && (!defined $pending || $pending > 20)) {
		system(qq{setsid sh -c 'bluetoothctl --timeout 3 info $mac > "$next" 2>/dev/null; mv -f "$next" "$dest"' </dev/null >/dev/null 2>&1 &});
	}
	return _identity_from_file($mac, $dest);
}

sub _identity_from_file {
	my ($mac, $path) = @_;
	open my $fh, '<', $path or return;
	local $/;
	my $out = <$fh> // '';
	close $fh;
	return unless $out =~ /^\s*Name:\s*(.+)$/m;
	my $raw = $1;
	$raw =~ s/\s+$//;
	my $sub = $raw =~ /svs/i || $out =~ /1fee6acf-a826-4e37-9635-4d8a01642c5d/i;
	my $anthem = $out =~ /5461b27b-e747-4867-bb63-6d0397e5fb57/i || $raw =~ /dynamo|abyss|defiance|^s23/i;
	return unless $sub || $anthem;
	my $name = $raw;
	$name = $1 if $raw =~ /\|([^|]+)$/;
	$name =~ s/^\s+|\s+$//g;
	return {
		id      => $mac,
		name    => $name || $raw,
		raw     => $raw,
		role    => 'subwoofer',
		profile => $sub ? 'svs' : 'anthem-sub',
		address => $mac,
	};
}

sub _after_endpoint {
	my ($action, $result) = @_;
	return unless $result && $result->{ok};
	if ($action eq 'close_endpoint' || $action eq 'remove_device') {
		_release_endpoint($result->{device});
		_forget_output($result->{device}) if $action eq 'remove_device';
		return;
	}
	if ($action eq 'open_endpoint' || $action eq 'set_wake' || $action eq 'add_device') {
		_maybe_pair_added($result->{device}) if $action eq 'add_device';
		_endpoint_apply();
	}
}

sub _onEndpointPower {
	my $request = shift;
	return unless $request && eval { $request->isCommand([['power']]) };
	my $client = $request->client || return;
	my $id = lc($client->id || '');
	return unless _endpoint_player($id);
	_endpoint_apply();
}

sub _onEndpointClient {
	my $request = shift;
	return unless $request && eval { $request->isCommand([['client'], ['new']]) };
	my $client = $request->client || return;
	my $id = lc($client->id || '');
	return unless _endpoint_player($id);
	_endpoint_apply();
}

sub _endpoint_player {
	my ($player_id) = @_;
	return 0 unless $player_id;
	my $state = eval { state() } or return 0;
	for my $device (@{ $state->{devices} || [] }) {
		return 1 if $device && $device->{endpoint} && lc($device->{player_id} || '') eq $player_id;
	}
	return 0;
}

sub _arm_endpoint_watch {
	Slim::Utils::Timers::killTimers($endpoint_watch, \&_endpoint_watch);
	Slim::Utils::Timers::setTimer($endpoint_watch, time() + ENDPOINT_EVERY_SECS, \&_endpoint_watch);
}

sub _stop_endpoint_watch {
	Slim::Utils::Timers::killTimers($endpoint_watch, \&_endpoint_watch);
	Slim::Utils::Timers::killTimers($endpoint_restart, \&_endpoint_apply);
}

sub _endpoint_watch {
	_arm_endpoint_watch();
	_endpoint_apply();
}

# Start or stop the squeezelite that belongs to each associated output.
# bluetoothctl and squeezelite run in another process. This thread only
# reads a file, checks a pid, and spawns.
sub _endpoint_apply {
	my $state = eval { state() } or return;
	my $opened = Plugins::Bluetooth::Registry::ensure_endpoints($state);
	if (@$opened) {
		commit($state);
		$log->info('endpoint opened ' . join(',', @$opened));
	}
	my %live;
	my $reclass = 0;
	for my $device (@{ $state->{devices} || [] }) {
		next unless $device && $device->{endpoint} && $device->{player_id};
		my $heard = Plugins::Bluetooth::Registry::output_kind($device->{name} || '');
		if ($heard eq 'headphone' && ($device->{kind} || '') ne 'headphone') {
			$device->{kind} = 'headphone';
			$device->{wake} = 'follow';
			$reclass = 1;
		}
		my $bt = uc($device->{address} || '');
		next unless $bt =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
		_refresh_conn($bt);
		_note_repair_result($bt);
		_watch_output_link($device, $bt);
		my $connected = _bt_connected($bt);
		my $powered = 1;
		if (($device->{kind} || '') ne 'headphone' && ($device->{wake} || '') eq 'always') {
			$powered = _player_powered($device->{player_id});
		}
		my $plan = Plugins::Bluetooth::Registry::endpoint_plan($device, $connected, $powered);
		_apply_plan($device, $plan);
		$live{$device->{player_id}} = 1;
	}
	commit($state) if $reclass;
	_flush_pair_requests();
	_reap_orphan_players(\%live);
}

sub _player_powered {
	my ($player_id) = @_;
	return 0 unless $player_id;
	my $client = eval { Slim::Player::Client::getClient($player_id) };
	return 0 unless $client;
	return $client->power() ? 1 : 0;
}

sub _bt_connected {
	my ($mac) = @_;
	$mac = uc($mac || '');
	return 0 unless $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
	open my $fh, '<', "/tmp/lyrion-bt-conn-$mac.txt" or return 0;
	local $/;
	my $text = <$fh> // '';
	close $fh;
	return $text =~ /Connected:\s*yes/i ? 1 : 0;
}

# The connection file only. The settings page does not ask BlueZ again.
sub connected_cached {
	my ($address) = @_;
	return _bt_connected($address) ? 1 : 0;
}

# Re-pair status for one local output. Files are read and left in place.
sub repair_status {
	my ($device) = @_;
	my $mac = Plugins::Bluetooth::Registry::output_local_mac($device);
	return unless $mac;
	my $lock = "/tmp/lyrion-bt-repair-$mac.lock";
	my $lock_age;
	if (-f $lock) {
		$lock_age = time() - ((stat $lock)[9] || time());
	}
	return Plugins::Bluetooth::Registry::repair_view({
		info     => _read_file("/tmp/lyrion-bt-conn-$mac.txt"),
		result   => _read_file("/tmp/lyrion-bt-repair-$mac.result"),
		state    => _repair_state_load($mac),
		lock_age => $lock_age,
		now      => time(),
	});
}

sub _refresh_conn {
	my ($mac) = @_;
	my $bin = _bluetoothctl();
	return unless $bin;
	my $dest = "/tmp/lyrion-bt-conn-$mac.txt";
	my $next = "$dest.next";
	my $age = -f $dest ? time() - (stat $dest)[9] : undef;
	my $pending = -f $next ? time() - (stat $next)[9] : undef;
	return if defined $age && $age < 4;
	return if defined $pending && $pending < 8;
	system(qq{setsid sh -c '$bin --timeout 2 info $mac > "$next" 2>/dev/null; mv -f "$next" "$dest"' </dev/null >/dev/null 2>&1 &});
}

sub _bluetoothctl {
	return '/usr/local/bin/bluetoothctl' if -x '/usr/local/bin/bluetoothctl';
	return '/usr/bin/bluetoothctl' if -x '/usr/bin/bluetoothctl';
	return '';
}

sub _sq {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

sub _apply_plan {
	my ($device, $plan) = @_;
	return unless $device && $plan;
	my $id = $device->{player_id} or return;
	my $bt = uc($device->{address} || '');
	if (!$plan->{run}) {
		_stop_player($id);
		return;
	}
	my $current = _running_output($id);
	if ($current ne ($plan->{output} || '')) {
		if (_player_pid($id)) {
			_stop_player($id);
			Slim::Utils::Timers::setTimer($endpoint_restart, time() + 1, \&_endpoint_apply);
			return;
		}
		_start_player($device, $plan->{output});
	}
	if ($plan->{connect}) {
		_bt_link('connect', $bt);
	} elsif ($plan->{disconnect}) {
		_bt_link('disconnect', $bt);
	}
}

sub _release_endpoint {
	my ($device) = @_;
	return unless $device;
	_stop_player($device->{player_id}) if $device->{player_id};
	my $bt = uc($device->{address} || '');
	_bt_link('disconnect', $bt) if $bt =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
}

sub _start_player {
	my ($device, $output) = @_;
	my $id = $device->{player_id} or return;
	return unless -x '/usr/local/bin/squeezelite';
	return if $endpoint_spawn_at{$id} && time() - $endpoint_spawn_at{$id} < 8;
	my $argv = Plugins::Bluetooth::Registry::squeezelite_argv($device, $output);
	return unless $argv && @$argv;
	$endpoint_spawn_at{$id} = time();
	my $pidfile = "/tmp/lyrion-bt-player-$id.pid";
	my $mark = "/tmp/lyrion-bt-player-$id.out";
	my $logf = "/tmp/lyrion-bt-player-$id.log";
	unlink $logf if -f $logf && -s $logf > 65536;
	if (open my $fh, '>', $mark) {
		print $fh $output;
		close $fh;
	}
	my $inner = 'echo $$ > ' . _sq($pidfile) . '; exec ' . join(' ', map { _sq($_) } @$argv);
	system('setsid sh -c ' . _sq($inner) . ' >> ' . _sq($logf) . ' 2>&1 </dev/null &');
	$log->info('endpoint start player=' . $id . ' output=' . $output . ' name=' . ($device->{name} || ''));
}

sub _stop_player {
	my ($id) = @_;
	return unless $id;
	my $pid = _player_pid($id) or return;
	if ($endpoint_stop_at{$id} && time() - $endpoint_stop_at{$id} < 2) {
		kill 'KILL', $pid;
		$log->info("endpoint kill player=$id pid=$pid");
	} else {
		$endpoint_stop_at{$id} = time();
		kill 'TERM', $pid;
		$log->info("endpoint stop player=$id pid=$pid");
	}
}

sub _player_pid {
	my ($id) = @_;
	return unless $id && $id =~ /^[0-9a-f:]{17}$/;
	open my $fh, '<', "/tmp/lyrion-bt-player-$id.pid" or return;
	my $pid = <$fh> // '';
	close $fh;
	$pid =~ s/\D//g;
	return unless $pid && $pid =~ /^\d+$/;
	return unless kill 0, $pid;
	# BusyBox ps has no -p. squeezelite also writes NULs over the colons
	# in its argv, so match the hex of the player MAC in /proc/cmdline.
	my $args = '';
	if (open my $cmd, '<', "/proc/$pid/cmdline") {
		local $/;
		$args = <$cmd> // '';
		close $cmd;
	}
	return unless $args =~ /squeezelite/;
	my $want = lc $id;
	$want =~ s/[^0-9a-f]//g;
	my $got = lc $args;
	$got =~ s/\0/ /g;
	$got =~ s/[^0-9a-f]//g;
	return unless $want ne '' && index($got, $want) >= 0;
	return $pid;
}

sub _running_output {
	my ($id) = @_;
	return '' unless _player_pid($id);
	open my $fh, '<', "/tmp/lyrion-bt-player-$id.out" or return '';
	my $out = <$fh> // '';
	close $fh;
	chomp $out;
	return $out;
}

sub _read_file {
	my ($path) = @_;
	return '' unless $path && open my $fh, '<', $path;
	local $/;
	my $text = <$fh> // '';
	close $fh;
	return $text;
}

sub _read_file_mtime {
	my ($path) = @_;
	return ('', 0) unless $path && -f $path;
	my $mtime = (stat _)[9] || 0;
	return (_read_file($path), $mtime);
}

sub _repair_state_path {
	my ($mac) = @_;
	return "/tmp/lyrion-bt-repair-$mac.state";
}

sub _repair_state_load {
	my ($mac) = @_;
	my $state = { attempts => 0, cooldown_until => 0, seen_log_mtime => 0 };
	open my $fh, '<', _repair_state_path($mac) or return $state;
	while (my $line = <$fh>) {
		$state->{attempts} = $1 if $line =~ /^attempts\s+(\d+)/;
		$state->{cooldown_until} = $1 if $line =~ /^cooldown\s+(\d+)/;
		$state->{seen_log_mtime} = $1 if $line =~ /^seen\s+(\d+)/;
	}
	close $fh;
	return $state;
}

sub _repair_state_save {
	my ($mac, $state) = @_;
	$state ||= {};
	open my $fh, '>', _repair_state_path($mac) or return;
	print $fh 'attempts ' . ($state->{attempts} || 0) . "\n";
	print $fh 'cooldown ' . ($state->{cooldown_until} || 0) . "\n";
	print $fh 'seen ' . ($state->{seen_log_mtime} || 0) . "\n";
	close $fh;
}

sub _repair_state_store {
	my ($mac, $prev, $decision) = @_;
	my $next = {
		attempts => $decision->{attempts} || 0,
		cooldown_until => $decision->{cooldown_until} || 0,
		seen_log_mtime => $decision->{seen_log_mtime} || 0,
	};
	return if ($prev->{attempts} || 0) == $next->{attempts}
		&& ($prev->{cooldown_until} || 0) == $next->{cooldown_until}
		&& ($prev->{seen_log_mtime} || 0) == $next->{seen_log_mtime};
	_repair_state_save($mac, $next);
}

sub _repair_lock_path {
	my ($mac) = @_;
	return "/tmp/lyrion-bt-repair-$mac.lock";
}

sub _repair_busy {
	my ($mac) = @_;
	my $path = _repair_lock_path($mac);
	return 0 unless -f $path;
	my $age = time() - (stat _)[9];
	if ($age > REPAIR_LOCK_SECS) {
		unlink $path;
		$log->info("repair lock stale mac=$mac");
		return 0;
	}
	return 1;
}

sub _repair_try_lock {
	my ($mac) = @_;
	return 0 if _repair_busy($mac);
	open my $fh, '>', _repair_lock_path($mac) or return 0;
	print $fh time() . "\n";
	close $fh;
	return 1;
}

sub _mark_removed {
	my ($mac) = @_;
	my $until = time() + REMOVED_KEEP_SECS;
	open my $fh, '>', "/tmp/lyrion-bt-removed-$mac" or return 0;
	print $fh "$until\n";
	close $fh;
	return 1;
}

sub _clear_removed {
	my ($mac) = @_;
	unlink "/tmp/lyrion-bt-removed-$mac" if $mac;
}

sub _removed_active {
	my ($mac) = @_;
	my $path = "/tmp/lyrion-bt-removed-$mac";
	return 0 unless -f $path;
	if (Plugins::Bluetooth::Registry::removed_pending(_read_file($path), time())) {
		return 1;
	}
	unlink $path;
	return 0;
}

sub _removed_skip {
	my %skip;
	my $now = time();
	for my $path (glob '/tmp/lyrion-bt-removed-*') {
		next unless $path =~ m{/lyrion-bt-removed-((?:[0-9A-F]{2}:){5}[0-9A-F]{2})$};
		my $mac = $1;
		if (Plugins::Bluetooth::Registry::removed_pending(_read_file($path), $now)) {
			$skip{$mac} = 1;
		} else {
			unlink $path;
		}
	}
	return \%skip;
}

sub _drop_paired_line {
	my ($mac) = @_;
	my $path = '/tmp/lyrion-bt-paired.txt';
	return unless -f $path;
	my $text = _read_file($path);
	my $next = Plugins::Bluetooth::Registry::without_paired_mac($text, $mac);
	return if $next eq $text;
	open my $fh, '>', $path or return;
	print $fh $next;
	close $fh;
}

sub _clear_output_cache {
	my ($mac) = @_;
	unlink "/tmp/lyrion-bt-conn-$mac.txt";
	unlink "/tmp/lyrion-bt-conn-$mac.txt.next";
	unlink "/tmp/lyrion-bt-connect-$mac.log";
	unlink "/tmp/lyrion-bt-disconnect-$mac.log";
	unlink "/tmp/lyrion-bt-repair-$mac.state";
	unlink "/tmp/lyrion-bt-repair-$mac.result";
	delete $connect_issued_at{$mac};
	delete $pair_requested{$mac};
}

sub _output_kind_of {
	my ($device) = @_;
	my $kind = $device->{kind} || Plugins::Bluetooth::Registry::output_kind($device->{name} || '') || '';
	return $kind eq 'headphone' ? 'headphone' : 'speaker';
}

sub _spawn_shell {
	my ($script) = @_;
	return 0 unless defined $script && $script ne '';
	system('setsid sh -c ' . _sq($script) . ' </dev/null >/dev/null 2>&1 &');
	return 1;
}

sub _note_no_bluetoothctl {
	my ($mac) = @_;
	return if $seen_logged{"nobt:$mac"};
	$seen_logged{"nobt:$mac"} = 1;
	$log->info("bluetoothctl missing mac=$mac");
}

sub _spawn_repair {
	my ($mac, $reason, $kind) = @_;
	my $bin = _bluetoothctl();
	if (!$bin) {
		unlink _repair_lock_path($mac);
		_note_no_bluetoothctl($mac);
		return 0;
	}
	my $logf = "/tmp/lyrion-bt-repair-$mac.log";
	unlink $logf if -f $logf && -s _ > 65536;
	my $script = Plugins::Bluetooth::Registry::repair_script({
		mac => $mac,
		bin => $bin,
		kind => $kind,
		reason => $reason,
	});
	if (!$script) {
		unlink _repair_lock_path($mac);
		return 0;
	}
	# Unlink before the shell exists. stop_if_removed must not treat the
	# remove this add replaces as a cancel of the new pairing.
	_clear_removed($mac) if ($reason || '') eq 'add';
	_spawn_shell($script);
	$log->info("repair start mac=$mac reason=$reason kind=" . ($kind || ''));
	$log->info("repair mac=$mac headphones must be in pairing mode") if ($kind || '') eq 'headphone';
	return 1;
}

sub _spawn_user_pair {
	my ($mac, $kind) = @_;
	return 0 if _bluetooth_input_playing();
	return 0 if _repair_busy($mac);
	return 0 unless _bluetoothctl();
	return 0 unless _repair_try_lock($mac);
	my $state = _repair_state_load($mac);
	$state->{attempts} = 1;
	$state->{cooldown_until} = 0;
	_repair_state_save($mac, $state);
	return _spawn_repair($mac, 'add', $kind);
}

sub _maybe_pair_added {
	my ($device) = @_;
	my $mac = Plugins::Bluetooth::Registry::output_local_mac($device) or return;
	# Clear before endpoint apply and before any deferred spawn. The conn
	# cache is missing for a new or just-removed output, so it cannot decide
	# pairing. The add script asks bluetoothctl.
	_clear_removed($mac);
	my $kind = _output_kind_of($device);
	if (_spawn_user_pair($mac, $kind)) {
		delete $pair_requested{$mac};
		return;
	}
	$pair_requested{$mac} = $kind;
	$log->info("output pair deferred mac=$mac");
}

sub _forget_output {
	my ($device) = @_;
	my $mac = Plugins::Bluetooth::Registry::output_local_mac($device) or return;
	_mark_removed($mac);
	_drop_paired_line($mac);
	_clear_output_cache($mac);
	my $bin = _bluetoothctl();
	if (!$bin) {
		$log->info("bluez remove skipped, no bluetoothctl mac=$mac");
		return;
	}
	my $script = Plugins::Bluetooth::Registry::remove_script({ mac => $mac, bin => $bin });
	return unless $script;
	_spawn_shell($script);
	$log->info("bluez remove mac=$mac");
}

# Automatic re-pair for one local output endpoint. Follow-mode headphones are
# not connected here when they are only powered off or out of range.
sub _consider_repair {
	my ($device, $mac) = @_;
	return unless $device && $device->{endpoint};
	return if _bluetooth_input_playing();
	return if _removed_active($mac);
	return if _repair_busy($mac);
	if (!_bluetoothctl()) {
		_note_no_bluetoothctl($mac);
		return;
	}
	my $state = _repair_state_load($mac);
	my ($info, $info_mtime) = _read_file_mtime("/tmp/lyrion-bt-conn-$mac.txt");
	my ($clog, $mtime) = _read_file_mtime("/tmp/lyrion-bt-connect-$mac.log");
	my $decision = Plugins::Bluetooth::Registry::repair_decision({
		info => $info,
		info_mtime => $info_mtime,
		connect_log => $clog,
		connect_log_mtime => $mtime,
		connect_issued => $connect_issued_at{$mac} || 0,
		attempts => $state->{attempts} || 0,
		cooldown_until => $state->{cooldown_until} || 0,
		seen_log_mtime => $state->{seen_log_mtime} || 0,
		locked => 0,
		now => time(),
	});
	if ($decision->{action} ne 'repair') {
		_repair_state_store($mac, $state, $decision);
		if ($decision->{action} eq 'none'
			&& ($decision->{cooldown_until} || 0) > time()
			&& ($decision->{cooldown_until} || 0) != ($state->{cooldown_until} || 0)) {
			$log->info('repair cooldown mac=' . $mac . ' until=' . $decision->{cooldown_until});
		}
		return;
	}
	return unless _repair_try_lock($mac);
	_repair_state_store($mac, $state, $decision);
	_spawn_repair($mac, $decision->{reason}, _output_kind_of($device));
}

sub _note_repair_result {
	my ($mac) = @_;
	return unless $mac && $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
	my $path = "/tmp/lyrion-bt-repair-$mac.result";
	return unless -f $path;
	my $text = _read_file($path);
	unlink $path;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return if $text eq '';
	$log->info("repair result mac=$mac $text");
}

sub _flush_pair_requests {
	for my $mac (keys %pair_requested) {
		next unless $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
		_note_repair_result($mac);
		if (_spawn_user_pair($mac, $pair_requested{$mac})) {
			delete $pair_requested{$mac};
		}
	}
}

sub _watch_output_link {
	my ($device, $mac) = @_;
	$mac = uc($mac || '');
	my $local = Plugins::Bluetooth::Registry::output_local_mac($device);
	return unless $local && $mac eq $local;
	if ($pair_requested{$mac}) {
		if (_spawn_user_pair($mac, $pair_requested{$mac})) {
			delete $pair_requested{$mac};
		}
		return;
	}
	_consider_repair($device, $mac);
}

sub _bt_link {
	my ($verb, $mac) = @_;
	return unless $verb && $mac && $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
	my $bin = _bluetoothctl() or return;
	my $key = "$verb:$mac";
	return if $endpoint_link_at{$key} && time() - $endpoint_link_at{$key} < 10;
	$endpoint_link_at{$key} = time();
	# Record the connect before the file is rewritten so a later tick can tell
	# this attempt from the previous log. Headphones are not connected here
	# just because they are disconnected; endpoint_plan decides that.
	$connect_issued_at{$mac} = time() if $verb eq 'connect';
	system(qq{setsid sh -c '$bin --timeout 8 $verb $mac > "/tmp/lyrion-bt-$verb-$mac.log" 2>&1' </dev/null >/dev/null 2>&1 &});
	$log->info("endpoint $verb $mac");
}

sub _reap_orphan_players {
	my ($live) = @_;
	$live ||= {};
	for my $path (glob '/tmp/lyrion-bt-player-*.pid') {
		next unless $path =~ m{/lyrion-bt-player-([0-9a-f:]{17})\.pid$};
		my $id = $1;
		next if $live->{$id};
		_stop_player($id);
	}
}

sub found {
	my ($state) = @_;
	my %have;
	for my $device (@{ $state->{devices} || [] }) {
		$have{uc($device->{address})} = 1 if $device->{address};
		$have{uc($device->{id})} = 1 if $device->{id};
	}
	open my $fh, '<', '/tmp/lyrion-bt-scan.txt' or return [];
	local $/;
	my $text = <$fh> // '';
	close $fh;
	my @rows;
	for my $row (@{ Plugins::Bluetooth::Registry::rows_from_scan($text) }) {
		next if $row->{role} eq 'subwoofer';
		next if ($row->{raw} || '') =~ /^[0-9A-F]{2}(?:-[0-9A-F]{2}){5}$/i;
		next if $have{$row->{address}} || $have{$row->{id}};
		unless ($seen_logged{$row->{address}}) {
			$seen_logged{$row->{address}} = 1;
			$log->info("seen address=$row->{address} name=$row->{raw} role=" . ($row->{role} || 'unknown'));
		}
		push @rows, {
			id   => $row->{id},
			name => $row->{name},
			role => $row->{role},
		};
	}
	return \@rows;
}

sub _device_mac {
	my ($state, $id) = @_;
	$state ||= eval { state() };
	return unless $id;
	if ($state) {
		my $device = _device_by_id($state, $id);
		if ($device) {
			my $addr = $device->{address} || $device->{id} || '';
			return $addr if $addr;
		}
	}
	return $id if $id =~ /^[0-9A-Fa-f:]{17}$/;
	return;
}

sub _bluealsa_mac_from_url {
	my ($url) = @_;
	return unless defined $url && $url ne '';
	return $1 if $url =~ /bluealsa:DEV=([^,;\s]+)/i;
	return;
}

sub _playlist_url {
	my ($client) = @_;
	return '' unless $client;
	my $url = eval { Slim::Player::Playlist::url($client) } || '';
	if (!$url) {
		my $song = eval { $client->playingSong };
		if ($song) {
			$url = eval { $song->currentTrack()->url } || eval { $song->track()->url } || '';
		}
	}
	return $url || '';
}

sub _bluealsa_mac_in_use {
	my ($want) = @_;
	return 0 unless Slim::Player::Client->can('clients');
	for my $c (Slim::Player::Client::clients()) {
		next unless $c;
		next unless eval { $c->isPlaying };
		my $mac = _bluealsa_mac_from_url(_playlist_url($c));
		next unless $mac;
		return 1 if !$want || uc($mac) eq uc($want);
	}
	return 0;
}

sub _mac_in_cmdline {
	my ($cmd, $mac) = @_;
	return 1 unless $mac;
	my $hex = uc($mac);
	$hex =~ s/[^0-9A-F]//g;
	return 0 unless $hex =~ /^[0-9A-F]{12}$/;
	my $colon = join(':', unpack('(A2)*', $hex));
	my $dash  = join('-', unpack('(A2)*', $hex));
	return $cmd =~ /\Q$colon\E/i || $cmd =~ /\Q$dash\E/i || $cmd =~ /\Q$hex\E/i;
}

sub _proc_cmdline {
	my ($pid) = @_;
	my $path = "/proc/$pid/cmdline";
	open(my $fh, '<', $path) or return;
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	$raw =~ s/\0/ /g;
	$raw =~ s/\s+\z//;
	return $raw;
}

sub _arecord_bluealsa_pids {
	my ($mac) = @_;
	my @pids;
	if (opendir(my $dh, '/proc')) {
		while (my $pid = readdir($dh)) {
			next unless $pid =~ /^\d+$/;
			next if $pid <= 1;
			my $cmd = _proc_cmdline($pid) || next;
			next unless $cmd =~ /(?:^|[\/\s])arecord(?:\s|$)/;
			next unless $cmd =~ /bluealsa/i;
			next unless _mac_in_cmdline($cmd, $mac);
			push @pids, $pid;
		}
		closedir $dh;
	}
	return @pids;
}

# Kill leftover WaveInput arecord captures for a Bluetooth (bluealsa) device.
# Without a MAC, only processes whose command line contains both arecord and
# bluealsa are targeted — never a generic arecord, never pkill -f.
sub _reap_arecord {
	my ($mac) = @_;
	my @pids = _arecord_bluealsa_pids($mac);
	return 0 unless @pids;
	for my $pid (@pids) {
		$log->info("reaping arecord pid=$pid" . ($mac ? " mac=$mac" : ''));
		kill 'TERM', $pid;
	}
	select(undef, undef, undef, 0.25);
	for my $pid (_arecord_bluealsa_pids($mac)) {
		$log->info("arecord pid=$pid still alive, sending KILL");
		kill 'KILL', $pid;
	}
	return 1;
}

sub _reap_arecord_timer {
	my ($client, $mac) = @_;
	if ($mac) {
		return if _bluealsa_mac_in_use($mac);
		_reap_arecord($mac);
		return;
	}
	return if _bluealsa_mac_in_use();
	_reap_arecord();
}

sub _onPlaylistEvent {
	my $request = shift;
	my $client = $request->client() || return;
	my $url = _playlist_url($client);
	my $mac = _bluealsa_mac_from_url($url);
	# After stop the current URL may already be empty. Fall back to the
	# last Bluetooth input this plugin started on that player.
	if (!$mac && $client) {
		my $active = $prefs->get('active_input') || {};
		my $id = ref $active eq 'HASH' ? $active->{lc $client->id} : undef;
		$mac = _device_mac(eval { state() }, $id) if $id;
		return if $mac && eval { $client->isPlaying };
	}
	Slim::Utils::Timers::killTimers($client, \&_reap_arecord_timer);
	Slim::Utils::Timers::setTimer($client, time() + 1, \&_reap_arecord_timer, $mac);
}

1;
