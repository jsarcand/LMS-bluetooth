package Plugins::Bluetooth::Settings;

use strict;
use warnings;
use utf8;

use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

use Plugins::Bluetooth::Plugin;
use Plugins::Bluetooth::Registry;

my $prefs = preferences('plugin.bluetooth');

use constant SETTINGS_URL => 'plugins/Bluetooth/settings/basic.html';

sub name {
	my $name = 'PLUGIN_BLUETOOTH';
	return eval { Slim::Web::HTTP::CSRF->protectName($name) } || $name;
}

sub page {
	return eval { Slim::Web::HTTP::CSRF->protectURI(SETTINGS_URL) } || SETTINGS_URL;
}

sub prefs {
	return ($prefs);
}

sub _notice_for {
	my ($result) = @_;
	return Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_ERR') unless $result && $result->{ok};
	return Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SUB_WAIT') if $result->{pending};
	my $notice = $result->{notice} || '';
	return Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_INPUT_STARTED') if $notice eq 'input';
	return Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SUB_CLOSED') if $notice eq 'sub_closed';
	return Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SAVED');
}

# Cards keep the registry shape. Address, repair, and stored sub values are
# added here. Repair and sub panels only read files that already exist.
sub _enrich_cards {
	my ($cards, $view, $players) = @_;
	my %device = map { $_->{id} => $_ } @{ $view->{devices} || [] };
	my %player_name = map { lc($_->{id}) => $_->{id} } @{ $players || [] };
	my $active = $prefs->get('active_input') || {};
	$active = {} unless ref $active eq 'HASH';
	for my $card (@{ $cards || [] }) {
		my $row = $device{$card->{id}} || {};
		for my $key (qw(address profile bridge_id bridge_sync player_id)) {
			$card->{$key} = defined $row->{$key} ? $row->{$key} : '';
		}
		if (($card->{role} || '') eq 'output') {
			my $kind = $card->{kind} || Plugins::Bluetooth::Registry::output_kind($card->{name});
			$card->{kind} = $kind;
			$card->{headphone} = (($row->{kind} || $kind || '') eq 'headphone') ? 1 : 0;
			my $repair = Plugins::Bluetooth::Plugin::repair_status($row);
			$card->{repair} = $repair if $repair;
		}
		if (($card->{role} || '') eq 'subwoofer') {
			$card->{sub} = Plugins::Bluetooth::Plugin::sub_panel($row);
		}
		next unless ($card->{role} || '') eq 'input';
		for my $link (@{ $card->{rows} || [] }) {
			my $pid = $link->{player_id} || '';
			my $chosen = $active->{lc $pid};
			$chosen = $active->{$pid} if !defined $chosen;
			$link->{active} = (defined $chosen && lc($chosen) eq lc($card->{id} || '')) ? 1 : 0;
			if ($link->{active} && $player_name{lc $pid}) {
				$card->{use_player} = $player_name{lc $pid};
			}
		}
	}
	return $cards;
}

sub handler {
	my ($class, $client, $params, $callback, $httpClient, $response) = @_;

	if ($params->{bt_action} && $params->{bt_action} eq 'scan') {
		Plugins::Bluetooth::Plugin::launch_scan();
		$params->{bt_notice} = Slim::Utils::Strings::string('PLUGIN_BLUETOOTH_SEARCHING');
	}
	elsif ($params->{bt_action}) {
		my $result = Plugins::Bluetooth::Plugin::apply_form($params);
		if ($result->{ok}) {
			$params->{bt_notice} = _notice_for($result);
		}
		else {
			$params->{bt_notice} = Plugins::Bluetooth::Plugin::error_text($result->{error});
		}
	}

	Plugins::Bluetooth::Plugin::refresh_subs();
	my $state = Plugins::Bluetooth::Plugin::state();
	my %names;
	my %live;
	for my $player (@{ Plugins::Bluetooth::Plugin::players() }) {
		$names{lc $player->{id}} = $player->{name};
	}
	for my $device (@{ $state->{devices} || [] }) {
		next unless $device && $device->{id};
		$live{$device->{id}} = Plugins::Bluetooth::Plugin::connected_cached($device->{address} || '');
	}
	my $view = Plugins::Bluetooth::Registry::view($state);
	$params->{bt_players} = Plugins::Bluetooth::Plugin::players();
	$params->{bt_cards} = _enrich_cards(
		Plugins::Bluetooth::Registry::cards($state, \%names, \%live),
		$view,
		$params->{bt_players},
	);
	$params->{bt_found} = Plugins::Bluetooth::Plugin::found($state);
	$params->{bt_bridges} = $view->{bridges};
	$params->{bt_voice} = Plugins::Bluetooth::Registry::voice_settings({
		voice_enabled => $prefs->get('voice_enabled'),
		voice_url     => $prefs->get('voice_url'),
		voice_token   => $prefs->get('voice_token'),
	});

	return $class->SUPER::handler($client, $params, $callback, $httpClient, $response);
}

1;
