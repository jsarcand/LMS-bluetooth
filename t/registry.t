#!/usr/bin/perl
use strict;
use warnings;
use utf8;
use Test::More;
use FindBin;

require "$FindBin::Bin/../Bluetooth/Registry.pm";

my $state = { bridges => [], devices => [], links => [] };

ok(Plugins::Bluetooth::Registry::add_bridge($state, { id => 'audio', host => '192.168.1.4', port => 8765, name => 'Audio', token => 'secret' })->{ok});
is(Plugins::Bluetooth::Registry::view($state)->{bridges}[0]{has_token}, 1);
ok(!exists Plugins::Bluetooth::Registry::view($state)->{bridges}[0]{token});

my $added = Plugins::Bluetooth::Registry::add_device($state, {
	id => 'firetv', name => 'Fire TV', role => 'input', bridge_id => 'audio', address => 'aa:bb:cc:dd:ee:01',
});
ok($added->{ok});
is($added->{device}{bridge_sync}, 'pending');
ok(!Plugins::Bluetooth::Registry::add_device($state, { id => 'firetv', role => 'input' })->{ok});

ok(Plugins::Bluetooth::Registry::attach($state, { device_id => 'firetv', player_id => 'AA:BB:CC:DD:EE:10', drift_ms => 80 })->{ok});
ok(Plugins::Bluetooth::Registry::attach($state, { device_id => 'firetv', player_id => 'aa:bb:cc:dd:ee:11', drift_ms => 0 })->{ok});

my $view = Plugins::Bluetooth::Registry::view($state);
is($view->{links}[0]{delay_ms}, 280);
is($view->{links}[0]{apart}, 0);
is($view->{links}[1]{delay_ms}, 200);
is($view->{links}[1]{apart}, 1);

ok(Plugins::Bluetooth::Registry::set_drift($state, 'firetv', 'aa:bb:cc:dd:ee:10', -1000)->{ok});
is(Plugins::Bluetooth::Registry::view($state)->{links}[0]{delay_ms}, 60);

my $sub = Plugins::Bluetooth::Registry::add_device($state, { id => 'dynamo', name => 'Dynamo 10', role => 'subwoofer', profile => 'anthem-sub' });
ok($sub->{ok});
is($sub->{device}{bridge_sync}, 'local');
ok(Plugins::Bluetooth::Registry::attach($state, { device_id => 'dynamo', player_id => 'salon', drift_ms => 40 })->{ok});
my ($sublink) = grep { $_->{device_id} eq 'dynamo' } @{ Plugins::Bluetooth::Registry::view($state)->{links} };
is($sublink->{timing}, 'stored');
ok(!defined $sublink->{delay_ms});

ok(!Plugins::Bluetooth::Registry::remove_bridge($state, 'audio')->{ok});
ok(Plugins::Bluetooth::Registry::remove_device($state, 'firetv')->{ok});
ok(!grep { $_->{device_id} eq 'firetv' } @{ $state->{links} });
ok(Plugins::Bluetooth::Registry::remove_bridge($state, 'audio')->{ok});
ok(!Plugins::Bluetooth::Registry::attach($state, { device_id => 'missing', player_id => 'salon' })->{ok});
ok(!Plugins::Bluetooth::Registry::set_drift($state, 'dynamo', 'nobody', 10)->{ok});

is(Plugins::Bluetooth::Registry::role_from_name('S2306|Dynamo 10'), 'subwoofer');
is(Plugins::Bluetooth::Registry::role_from_name('Living Room Fire TV'), 'input');
is(Plugins::Bluetooth::Registry::role_from_name('Amazon Fire TV Remote'), 'remote');
is(Plugins::Bluetooth::Registry::remote_profile('Amazon Fire TV Remote'), 'firetv');
is(Plugins::Bluetooth::Registry::remote_profile('Xiaomi Mi Box S Remote'), 'xiaomi');
is(Plugins::Bluetooth::Registry::role_from_name('G20S PRO'), 'remote');
is(Plugins::Bluetooth::Registry::remote_profile('G20S PRO'), 'g20s');
is(Plugins::Bluetooth::Registry::remote_profile('WiiM Voice Remote'), '');
is(Plugins::Bluetooth::Registry::role_from_name('Salon Headphones'), 'output');

my $scan = <<'SCAN';
[NEW] Device 60:EF:AB:51:7B:6E S2306|Dynamo 10
[NEW] Device 60:EF:AB:27:65:8A S2303|Abyss 8
[NEW] Device AA:BB:CC:DD:EE:01 Living Room Fire TV
SCAN
my $rows = Plugins::Bluetooth::Registry::rows_from_scan($scan);
is($rows->[0]{name}, 'Abyss 8');
is($rows->[0]{role}, 'subwoofer');
is($rows->[0]{profile}, 'anthem-sub');
is($rows->[1]{name}, 'Dynamo 10');
my $empty = { bridges => [], devices => [], links => [] };
my $adopted = Plugins::Bluetooth::Registry::adopt_subs($empty, $rows);
is(scalar @$adopted, 2);
is($empty->{devices}[0]{role}, 'subwoofer');
is(scalar @{ Plugins::Bluetooth::Registry::adopt_subs($empty, $rows) }, 0);
my $chg = "[CHG] Device 60:EF:AB:27:65:8A RSSI: -60\n";
ok(grep { $_ eq '60:EF:AB:27:65:8A' } @{ Plugins::Bluetooth::Registry::macs_from_scan($chg) });
my $colored = "[\e[0;92mNEW\e[0m] Device 60:EF:AB:27:65:8A S2303|Abyss 8\n";
my $colored_rows = Plugins::Bluetooth::Registry::rows_from_scan($colored);
is($colored_rows->[0]{name}, 'Abyss 8');
is($colored_rows->[0]{role}, 'subwoofer');

my $paired = "Device 68:13:F3:FB:82:EA Jean-Sebastien's Fire TV\n[CHG] Device 60:EF:AB:27:65:8A RSSI: -60\n";
my $prows = Plugins::Bluetooth::Registry::rows_from_paired($paired);
is($prows->[0]{name}, "Jean-Sebastien's Fire TV");
is($prows->[0]{role}, 'input');
is($prows->[0]{profile}, 'a2dp-input');
my $handset = "Device AA:BB:CC:DD:EE:02 Amazon Fire TV Remote\n";
my $hrows = Plugins::Bluetooth::Registry::rows_from_paired($handset);
is($hrows->[0]{role}, 'remote');
is($hrows->[0]{profile}, 'firetv');

my $menu_cards = [
	{
		id => 'firetv', name => 'Fire TV', role => 'input',
		rows => [
			{ player_id => 'AA:BB', drift_ms => 80, active => 1 },
			{ player_id => 'cc:dd', drift_ms => 0 },
		],
	},
	{
		id => 'phones', name => 'Phones', role => 'output',
		rows => [ { player_id => 'aa:bb', drift_ms => -20 } ],
	},
	{
		id => 'other', name => 'Other', role => 'input',
		rows => [ { player_id => 'ee:ff', drift_ms => 0 } ],
	},
];
my $menu = Plugins::Bluetooth::Registry::player_menu($menu_cards, 'aa:bb');
is(scalar @{ $menu->{play} }, 1);
is($menu->{play}[0]{id}, 'firetv');
is($menu->{play}[0]{active}, 1);
is(scalar @{ $menu->{settings} }, 2);
is($menu->{settings}[1]{role}, 'output');
is($menu->{settings}[1]{drift_ms}, -20);
is(scalar @{ Plugins::Bluetooth::Registry::player_menu($menu_cards, '')->{play} }, 0);
my $pstate = { bridges => [], devices => [], links => [] };
is(scalar @{ Plugins::Bluetooth::Registry::adopt_paired($pstate, $prows) }, 1);
is($pstate->{devices}[0]{role}, 'input');
is(scalar @{ Plugins::Bluetooth::Registry::adopt_paired($pstate, $prows) }, 0);

my $cards = Plugins::Bluetooth::Registry::cards($state, { salon => 'Salon' });
is($cards->[0]{name}, 'Dynamo 10');
is($cards->[0]{rows}[0]{player_name}, 'Salon');
ok(!exists $cards->[0]{address});
ok(!exists $cards->[0]{rows}[0]{delay_ms});

is(Plugins::Bluetooth::Registry::output_kind('WH-1000XM5'), '');
is(Plugins::Bluetooth::Registry::output_kind('LE_WH-H900N (h.ear)'), 'headphone');
is(Plugins::Bluetooth::Registry::role_from_name('LE_WH-H900N (h.ear)'), 'output');
is(Plugins::Bluetooth::Registry::output_kind('Casque bureau'), 'headphone');
is(Plugins::Bluetooth::Registry::output_kind('Enceinte cuisine'), 'speaker');
is(Plugins::Bluetooth::Registry::player_mac('D8:3A:DD:2F:25:CD'), 'da:3a:dd:2f:25:cd');
is(Plugins::Bluetooth::Registry::player_mac('AA:BB:CC:DD:EE:FF'), 'aa:ba:cc:dd:ee:ff');
is(Plugins::Bluetooth::Registry::role_from_name('Casque bureau'), 'output');

my $phones = "Device AA:BB:CC:DD:EE:22 Salon Headphones\n";
my $orows = Plugins::Bluetooth::Registry::rows_from_paired($phones);
is($orows->[0]{role}, 'output');
is($orows->[0]{profile}, 'a2dp-output');
my $ost = { bridges => [], devices => [], links => [] };
is(scalar @{ Plugins::Bluetooth::Registry::adopt_paired($ost, $orows) }, 1);
is($ost->{devices}[0]{endpoint}, 1);
is($ost->{devices}[0]{kind}, 'headphone');
is($ost->{devices}[0]{wake}, 'follow');
is($ost->{devices}[0]{player_id}, 'aa:ba:cc:dd:ee:22');
my $hid = $ost->{devices}[0]{id};
my $refused = Plugins::Bluetooth::Registry::attach($ost, { device_id => $hid, player_id => 'salon' });
ok(!$refused->{ok});
is($refused->{error}, 'endpoint');
ok(!@{ $ost->{links} });

my $off = Plugins::Bluetooth::Registry::endpoint_plan($ost->{devices}[0], 0, 1);
is($off->{run}, 0);
my $on = Plugins::Bluetooth::Registry::endpoint_plan($ost->{devices}[0], 1, 0);
is($on->{run}, 1);
is($on->{output}, 'bluealsa');
is($on->{connect}, 0);
$ost->{devices}[0]{wake} = 'always';
my $phones_stay = Plugins::Bluetooth::Registry::endpoint_plan($ost->{devices}[0], 0, 1);
is($phones_stay->{run}, 0, 'headphones are not woken by the platine');

my $speaker = Plugins::Bluetooth::Registry::add_device($ost, {
	id => 'AA:BB:CC:DD:EE:30', name => 'Enceinte terrasse', role => 'output', address => 'AA:BB:CC:DD:EE:30',
});
ok($speaker->{ok});
is($speaker->{device}{kind}, 'speaker');
is($speaker->{device}{wake}, 'follow');
ok(Plugins::Bluetooth::Registry::set_wake($ost, 'AA:BB:CC:DD:EE:30', 'always')->{ok});
ok(!Plugins::Bluetooth::Registry::set_wake($ost, $hid, 'always')->{ok});
my $asleep = Plugins::Bluetooth::Registry::endpoint_plan($ost->{devices}[-1], 0, 1);
is($asleep->{run}, 1);
is($asleep->{output}, 'null');
is($asleep->{connect}, 1);
my $awake = Plugins::Bluetooth::Registry::endpoint_plan($ost->{devices}[-1], 1, 1);
is($awake->{output}, 'bluealsa');
is($awake->{connect}, 0);
my $powered_off = Plugins::Bluetooth::Registry::endpoint_plan($ost->{devices}[-1], 1, 0);
is($powered_off->{run}, 1);
is($powered_off->{output}, 'null');
is($powered_off->{disconnect}, 1);

my $argv = Plugins::Bluetooth::Registry::squeezelite_argv($ost->{devices}[-1], 'bluealsa');
is($argv->[0], '/usr/local/bin/squeezelite');
ok((grep { $_ eq 'bluealsa:DEV=AA:BB:CC:DD:EE:30,PROFILE=a2dp' } @$argv) == 1);
ok((grep { $_ eq '-m' } @$argv) == 1);
ok((grep { /176400|Boss|hw:/ } @$argv) == 0);
my $silent = Plugins::Bluetooth::Registry::squeezelite_argv($ost->{devices}[-1], 'null');
ok((grep { $_ eq 'null' } @$silent) == 1);

ok(Plugins::Bluetooth::Registry::close_endpoint($ost, $hid)->{ok});
is($ost->{devices}[0]{endpoint}, 0);
is(Plugins::Bluetooth::Registry::endpoint_plan($ost->{devices}[0], 1, 1)->{run}, 0);
is(scalar @{ Plugins::Bluetooth::Registry::ensure_endpoints($ost) }, 0);
ok(Plugins::Bluetooth::Registry::open_endpoint($ost, $hid)->{ok});
is($ost->{devices}[0]{endpoint}, 1);

my $shown = Plugins::Bluetooth::Registry::cards($ost, {}, { $hid => 1 });
my ($phone_card) = grep { $_->{id} eq $hid } @$shown;
is($phone_card->{kind}, 'headphone');
is($phone_card->{connected}, 1);
ok(!exists $phone_card->{player_id});
ok(!exists $phone_card->{address});

my $kept = { bridges => [], devices => [], links => [] };
my $keep_rows = Plugins::Bluetooth::Registry::rows_from_paired("Device AA:BB:CC:DD:EE:22 Salon Headphones\nDevice AA:BB:CC:DD:EE:30 Enceinte cuisine\n");
is(scalar @{ Plugins::Bluetooth::Registry::adopt_paired($kept, $keep_rows, { 'AA:BB:CC:DD:EE:22' => 1 }) }, 1);
is($kept->{devices}[0]{address}, 'AA:BB:CC:DD:EE:30');
is(Plugins::Bluetooth::Registry::output_local_mac({ role => 'subwoofer', address => '60:EF:AB:27:65:8A' }), '');
is(Plugins::Bluetooth::Registry::output_local_mac({ role => 'input', address => 'AA:BB:CC:DD:EE:01' }), '');
is(Plugins::Bluetooth::Registry::output_local_mac({ role => 'remote', address => 'AA:BB:CC:DD:EE:02' }), '');
is(Plugins::Bluetooth::Registry::output_local_mac({ role => 'output', bridge_id => 'audio', address => 'AA:BB:CC:DD:EE:22' }), '');
is(Plugins::Bluetooth::Registry::output_local_mac({ role => 'output', address => 'aa:bb:cc:dd:ee:22', id => 'phones' }), 'AA:BB:CC:DD:EE:22');
is(Plugins::Bluetooth::Registry::output_local_mac({ role => 'output', id => 'aa:bb:cc:dd:ee:30' }), 'AA:BB:CC:DD:EE:30');

is(Plugins::Bluetooth::Registry::repair_reason(''), '');
is(Plugins::Bluetooth::Registry::repair_reason("\tPaired: yes\n\tConnected: no\n"), '');
is(Plugins::Bluetooth::Registry::repair_reason("\tPaired: no\n\tConnected: no\n"), 'unpaired');
is(Plugins::Bluetooth::Registry::repair_reason("Failed to connect: org.bluez.Error.Failed br-connection-key-missing\n"), 'key_missing');
is(Plugins::Bluetooth::Registry::repair_reason("Failed to connect: org.bluez.Error.Failed\n"), '');
is(Plugins::Bluetooth::Registry::repair_reason("Failed to connect: org.bluez.Error.Failed br-connection-page-timeout\n"), '');
is(Plugins::Bluetooth::Registry::repair_reason("org.bluez.Error.AuthenticationFailed\n"), 'auth_failed');
is(Plugins::Bluetooth::Registry::repair_reason("Authentication Failed\n"), 'auth_failed');
is(Plugins::Bluetooth::Registry::repair_reason("org.bluez.Error.AuthenticationRejected\n"), 'auth_rejected');
is(Plugins::Bluetooth::Registry::repair_reason("Authentication Rejected\n"), 'auth_rejected');
is(Plugins::Bluetooth::Registry::repair_reason("Authentication Canceled\n"), 'auth_canceled');
is(Plugins::Bluetooth::Registry::repair_reason("Authentication Cancelled\n"), 'auth_canceled');
is(Plugins::Bluetooth::Registry::repair_reason("Device 70:26:05:E3:6D:05 not available\n"), 'not_available');
is(Plugins::Bluetooth::Registry::repair_reason("Name: not available\n\tPaired: yes\n"), '');
ok(Plugins::Bluetooth::Registry::removed_pending("2000\n", 1500));
ok(!Plugins::Bluetooth::Registry::removed_pending("2000\n", 2000));
ok(!Plugins::Bluetooth::Registry::removed_pending('soon', 10));
my $paired_text = "Device AA:BB:CC:DD:EE:22 Salon Headphones\nDevice AA:BB:CC:DD:EE:30 Enceinte cuisine\n";
is(Plugins::Bluetooth::Registry::without_paired_mac($paired_text, 'aa:bb:cc:dd:ee:22'), "Device AA:BB:CC:DD:EE:30 Enceinte cuisine\n");
is(Plugins::Bluetooth::Registry::without_paired_mac($paired_text, 'nope'), $paired_text);

my $idle = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: yes\nConnected: no\n",
	now => 1000,
});
is($idle->{action}, 'none', 'paired but disconnected is not a repair');
is($idle->{attempts}, 0);

my $lost = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: yes\nConnected: no\n",
	connect_log => "Failed to connect: org.bluez.Error.Failed br-connection-key-missing\n",
	connect_log_mtime => 50,
	now => 1000,
});
is($lost->{action}, 'repair');
is($lost->{reason}, 'key_missing');
is($lost->{attempts}, 1);
is($lost->{seen_log_mtime}, 50);

my $again = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: yes\nConnected: no\n",
	connect_log => "Failed to connect: org.bluez.Error.Failed br-connection-key-missing\n",
	connect_log_mtime => 50,
	seen_log_mtime => 50,
	attempts => 1,
	now => 1000,
});
is($again->{action}, 'none');
is($again->{attempts}, 1);

my $old_log = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: yes\nConnected: no\n",
	connect_log => "br-connection-key-missing\n",
	connect_log_mtime => 50,
	now => 50 + 86400 + 5,
});
is($old_log->{action}, 'none', 'a day-old connect log does not unpair an idle headphone');

my $unpaired = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: no\nConnected: no\n",
	info_mtime => 990,
	now => 1000,
});
is($unpaired->{action}, 'repair');
is($unpaired->{reason}, 'unpaired');

my $stale_unpaired = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: no\nConnected: no\n",
	info_mtime => 100,
	now => 1000,
});
is($stale_unpaired->{action}, 'none');

my $gone = Plugins::Bluetooth::Registry::repair_decision({
	info => "Device 70:26:05:E3:6D:05 not available\n",
	now => 1000,
});
is($gone->{action}, 'repair');
is($gone->{reason}, 'not_available');

my $healthy = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: yes\nConnected: yes\n",
	connect_log => "br-connection-key-missing\n",
	connect_log_mtime => 50,
	attempts => 2,
	cooldown_until => 5000,
	now => 1000,
});
is($healthy->{action}, 'reset');
is($healthy->{attempts}, 0);
is($healthy->{cooldown_until}, 0);
is($healthy->{seen_log_mtime}, 50);

my $stale_healthy = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: yes\nConnected: yes\n",
	info_mtime => 100,
	attempts => 2,
	now => 1000,
});
is($stale_healthy->{action}, 'none');
is($stale_healthy->{attempts}, 2);

my $second = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: no\n",
	attempts => 1,
	now => 1000,
});
is($second->{action}, 'repair');
is($second->{attempts}, 2);

my $capped = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: no\n",
	attempts => 2,
	now => 1000,
});
is($capped->{action}, 'none');
is($capped->{cooldown_until}, 1000 + Plugins::Bluetooth::Registry::REPAIR_COOLDOWN_SECS());

my $cooling = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: no\n",
	attempts => 2,
	cooldown_until => 1600,
	now => 1500,
});
is($cooling->{action}, 'none');
is($cooling->{attempts}, 2);

my $cooled = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: no\n",
	attempts => 2,
	cooldown_until => 1600,
	now => 1600,
});
is($cooled->{action}, 'repair');
is($cooled->{attempts}, 1);

my $locked = Plugins::Bluetooth::Registry::repair_decision({
	info => "Paired: no\n",
	locked => 1,
	now => 1000,
});
is($locked->{action}, 'none');
is($locked->{attempts}, 0);

my $just_connected = Plugins::Bluetooth::Registry::repair_decision({
	info => '',
	info_mtime => 0,
	connect_log => "Failed to connect: org.bluez.Error.AuthenticationFailed\n",
	connect_log_mtime => 1000,
	connect_issued => 990,
	now => 1005,
});
is($just_connected->{action}, 'repair');
is($just_connected->{reason}, 'auth_failed');

my $script = Plugins::Bluetooth::Registry::repair_script({
	mac => '70:26:05:E3:6D:05',
	bin => '/usr/bin/bluetoothctl',
	kind => 'headphone',
	reason => 'key_missing',
});
ok($script);
like($script, qr/--timeout 8 remove/);
like($script, qr/--timeout 10 scan bredr/);
like($script, qr/--timeout 3 scan off/);
like($script, qr/--timeout 30 pair/);
like($script, qr/--timeout 8 trust/);
like($script, qr/--timeout 15 connect/);
like($script, qr/sudo -n "\$ft" -b/);
like($script, qr/put the headphones in pairing mode/);
unlike($script, qr/\bpkill\b|bluetoothd|systemctl/);
is(system('sh', '-n', '-c', $script), 0, 'repair script parses');
my $quote = sub {
	my ($s) = @_;
	$s =~ s/'/'\\''/g;
	return "'$s'";
};
is(system('sh -n -c ' . $quote->($script) . ' >/dev/null 2>&1'), 0, 'repair script survives shell quoting');
my $speaker_script = Plugins::Bluetooth::Registry::repair_script({
	mac => 'AA:BB:CC:DD:EE:30',
	bin => '/usr/local/bin/bluetoothctl',
	kind => 'speaker',
	reason => 'add',
});
like($speaker_script, qr/KIND="speaker"/);
like($speaker_script, qr/REASON="add"/);
like($speaker_script, qr/--timeout 3 info/);
like($speaker_script, qr/already paired/);
like($speaker_script, qr/if \[ "\$REASON" != "add" \]/);
like($speaker_script, qr/\[ "\$exp" -gt "\$\(date \+%s\)" \]/);
like($speaker_script, qr/backup failed; run sudo filetool\.sh -b/);
like($speaker_script, qr/put the device in pairing mode/);
is(system('sh', '-n', '-c', $speaker_script), 0, 'add repair script parses');
is(Plugins::Bluetooth::Registry::repair_script({ mac => 'nope', bin => '/usr/bin/bluetoothctl' }), '');
is(Plugins::Bluetooth::Registry::repair_script({ mac => '70:26:05:E3:6D:05', bin => 'bluetoothctl; id' }), '');

my $remove = Plugins::Bluetooth::Registry::remove_script({
	mac => '70:26:05:E3:6D:05',
	bin => '/usr/bin/bluetoothctl',
});
like($remove, qr/--timeout 8 remove/);
like($remove, qr/--timeout 2 devices Paired/);
like($remove, qr/lyrion-bt-remove-70:26:05:E3:6D:05\.log/);
unlike($remove, qr/\bpkill\b/);
is(system('sh', '-n', '-c', $remove), 0, 'remove script parses');
is(Plugins::Bluetooth::Registry::remove_script({ mac => 'bad', bin => '/usr/bin/bluetoothctl' }), '');

sub _slurp {
	my ($path) = @_;
	open my $fh, '<', $path or return '';
	local $/;
	my $text = <$fh> // '';
	close $fh;
	return $text;
}

sub _write_exec {
	my ($path, $body) = @_;
	open my $fh, '>', $path or die "open $path: $!";
	print $fh $body;
	close $fh;
	chmod 0755, $path;
}

sub _wipe_bt {
	my ($mac) = @_;
	my $flat = $mac;
	$flat =~ s/://g;
	unlink
		"/tmp/lyrion-bt-repair-$mac.log",
		"/tmp/lyrion-bt-repair-$mac.lock",
		"/tmp/lyrion-bt-repair-$mac.result",
		"/tmp/lyrion-bt-repair-$mac.state",
		"/tmp/lyrion-bt-removed-$mac",
		"/tmp/lyrion-bt-conn-$mac.txt",
		"/tmp/lyrion-bt-calls-$flat",
		"/tmp/lyrion-bt-info-$flat",
		"/tmp/lyrion-bt-info2-$flat",
		"/tmp/lyrion-bt-sudo-$flat",
		"/tmp/lyrion-bt-fakectl-$flat",
		"/tmp/lyrion-bt-sudodir-$flat/sudo";
	rmdir "/tmp/lyrion-bt-sudodir-$flat";
}

# Run one generated repair script against a fake bluetoothctl.
# info2, when set, is what the second info call prints.
sub _run_repair {
	my (%o) = @_;
	my $mac = $o{mac};
	my $flat = $mac;
	$flat =~ s/://g;
	_wipe_bt($mac);
	my $calls = "/tmp/lyrion-bt-calls-$flat";
	my $info = "/tmp/lyrion-bt-info-$flat";
	my $info2 = "/tmp/lyrion-bt-info2-$flat";
	open my $ih, '>', $info or die $!;
	print $ih $o{info};
	close $ih;
	if (defined $o{info2}) {
		open my $ih2, '>', $info2 or die $!;
		print $ih2 $o{info2};
		close $ih2;
	}
	if (defined $o{marker}) {
		open my $mh, '>', "/tmp/lyrion-bt-removed-$mac" or die $!;
		print $mh $o{marker}, "\n";
		close $mh;
	}
	my $bin = "/tmp/lyrion-bt-fakectl-$flat";
	_write_exec($bin, <<'SH');
#!/bin/sh
printf '%s\n' "$*" >> "$CALLS"
cmd=""
skip=0
for a in "$@"; do
	if [ "$skip" = 1 ]; then
		skip=0
		continue
	fi
	case "$a" in
		--timeout) skip=1 ;;
		*) cmd="$a"; break ;;
	esac
done
if [ "$cmd" = "info" ]; then
	n=$(grep -c ' info ' "$CALLS" 2>/dev/null || true)
	if [ -n "$INFO2" ] && [ -f "$INFO2" ] && [ "$n" -gt 1 ]; then
		cat "$INFO2"
	else
		cat "$INFO"
	fi
fi
exit 0
SH
	my $sudo_log = "/tmp/lyrion-bt-sudo-$flat";
	my $sudo_dir = "/tmp/lyrion-bt-sudodir-$flat";
	if ($o{fail_sudo}) {
		mkdir $sudo_dir or die $!;
		_write_exec("$sudo_dir/sudo", <<'SH');
#!/bin/sh
printf '%s\n' "$*" >> "$SUDO_LOG"
exit 1
SH
	}
	my $script = Plugins::Bluetooth::Registry::repair_script({
		mac => $mac,
		bin => $bin,
		kind => $o{kind} || 'speaker',
		reason => $o{reason} || 'add',
	});
	local $ENV{CALLS} = $calls;
	local $ENV{INFO} = $info;
	local $ENV{INFO2} = defined $o{info2} ? $info2 : '';
	local $ENV{SUDO_LOG} = $sudo_log;
	local $ENV{PATH} = "$sudo_dir:$ENV{PATH}" if $o{fail_sudo};
	my $rc = system('sh', '-c', $script);
	my $out = {
		rc => $rc,
		log => _slurp("/tmp/lyrion-bt-repair-$mac.log"),
		calls => _slurp($calls),
		result => _slurp("/tmp/lyrion-bt-repair-$mac.result"),
		conn => _slurp("/tmp/lyrion-bt-conn-$mac.txt"),
		sudo => _slurp($sudo_log),
	};
	_wipe_bt($mac);
	return $out;
}

my $paired_add = _run_repair(
	mac => 'FA:CE:00:00:00:11',
	reason => 'add',
	kind => 'headphone',
	info => "\tPaired: yes\n\tConnected: no\n",
	marker => time() + 600,
);
is($paired_add->{rc}, 0, 'paired add exits');
like($paired_add->{log}, qr/already paired/, 'paired add logs already paired');
unlike($paired_add->{log}, qr/repair cancelled/, 'paired add is not cancelled by the removed marker');
unlike($paired_add->{calls}, qr/\b(remove|pair|connect)\b/, 'paired add does not remove or pair');
like($paired_add->{calls}, qr/--timeout 3 info/, 'paired add checks live info');
like($paired_add->{result}, qr/already paired/);
like($paired_add->{conn}, qr/Paired:\s*yes/);

my $fresh_add = _run_repair(
	mac => 'FA:CE:00:00:00:12',
	reason => 'add',
	kind => 'speaker',
	info => "\tPaired: no\n\tConnected: no\n",
	info2 => "\tPaired: yes\n\tConnected: yes\n",
	fail_sudo => 1,
);
is($fresh_add->{rc}, 0, 'unpaired add exits');
unlike($fresh_add->{calls}, qr/\bremove\b/, 'unpaired add does not remove');
like($fresh_add->{calls}, qr/--timeout 10 scan bredr/);
like($fresh_add->{calls}, qr/--timeout 30 pair/);
like($fresh_add->{calls}, qr/--timeout 8 trust/);
like($fresh_add->{calls}, qr/--timeout 15 connect/);
like($fresh_add->{result}, qr/backup failed; run sudo filetool\.sh -b/, 'backup failure names filetool.sh -b');
like($fresh_add->{sudo}, qr/filetool\.sh -b/);

my $expired_add = _run_repair(
	mac => 'FA:CE:00:00:00:13',
	reason => 'add',
	kind => 'headphone',
	info => "Device FA:CE:00:00:00:13 not available\n",
	info2 => "\tPaired: no\n",
	marker => time() - 30,
);
is($expired_add->{rc}, 0, 'expired marker does not stop an add');
unlike($expired_add->{log}, qr/repair cancelled/);
unlike($expired_add->{calls}, qr/\bremove\b/, 'expired marker does not remove on add');
like($expired_add->{calls}, qr/--timeout 30 pair/);

my $junk_marker = _run_repair(
	mac => 'FA:CE:00:00:00:14',
	reason => 'key_missing',
	kind => 'speaker',
	info => "\tPaired: no\n",
	marker => 'soon',
);
unlike($junk_marker->{log}, qr/repair cancelled/, 'a non-numeric marker does not cancel');
like($junk_marker->{calls}, qr/\bremove\b/);
like($junk_marker->{calls}, qr/--timeout 30 pair/);

my $live_marker = _run_repair(
	mac => 'FA:CE:00:00:00:15',
	reason => 'key_missing',
	kind => 'headphone',
	info => "\tPaired: yes\n",
	marker => time() + 600,
);
like($live_marker->{log}, qr/repair cancelled; device was removed/);
like($live_marker->{calls}, qr/\bremove\b/, 'a live marker still removes');
unlike($live_marker->{calls}, qr/--timeout 30 pair/, 'a live marker does not pair');

my $stale_marker = _run_repair(
	mac => 'FA:CE:00:00:00:16',
	reason => 'key_missing',
	kind => 'speaker',
	info => "\tPaired: no\n",
	marker => time() - 5,
);
unlike($stale_marker->{log}, qr/repair cancelled/, 'an expired marker does not cancel a repair');
like($stale_marker->{calls}, qr/\bremove\b/);
like($stale_marker->{calls}, qr/--timeout 30 pair/);

my $edit_state = {
	bridges => [ { id => 'audio', name => 'Audio', host => '127.0.0.1', port => 8765, token => '' } ],
	devices => [ {
		id => 'firetv', name => 'Fire TV', role => 'input', address => 'AA:BB:CC:DD:EE:01',
		profile => 'a2dp-input', bridge_id => '', bridge_sync => 'local',
	} ],
	links => [],
};
my $edited = Plugins::Bluetooth::Registry::update_device($edit_state, {
	id => 'firetv', address => 'aa:bb:cc:dd:ee:09', profile => 'a2dp-input', bridge_id => 'audio',
});
ok($edited->{ok}, 'update device');
is($edited->{device}{address}, 'AA:BB:CC:DD:EE:09');
is($edited->{device}{bridge_id}, 'audio');
ok(!exists $edited->{device}{token}, 'device update does not carry a token');
my $bad_addr = Plugins::Bluetooth::Registry::update_device($edit_state, { id => 'firetv', address => 'nope' });
ok(!$bad_addr->{ok});
is($bad_addr->{error}, 'bad_address');
my $bad_profile = Plugins::Bluetooth::Registry::update_device($edit_state, { id => 'firetv', profile => 'has space' });
ok(!$bad_profile->{ok});
is($bad_profile->{error}, 'bad_profile');
my $cleared = Plugins::Bluetooth::Registry::update_device($edit_state, { id => 'firetv', bridge_id => '' });
ok($cleared->{ok});
is($cleared->{device}{bridge_id}, '');
is(Plugins::Bluetooth::Registry::view($edit_state)->{bridges}[0]{has_token}, 0);

my $no_repair = Plugins::Bluetooth::Registry::repair_view({ info => '', result => '', state => {}, now => 100 });
ok(!defined $no_repair, 'empty pairing text is not shown');
my $paired_view = Plugins::Bluetooth::Registry::repair_view({
	info => "\tPaired: yes\n\tConnected: no\n",
	result => '',
	state => { attempts => 0 },
	now => 1000,
});
ok($paired_view);
is($paired_view->{paired}, 1);
is($paired_view->{connected}, 0);
is($paired_view->{busy}, 0);
my $busy_view = Plugins::Bluetooth::Registry::repair_view({
	info => '',
	result => "pairing failed\n",
	state => { attempts => 2, cooldown_until => 5000 },
	lock_age => 10,
	now => 1000,
});
is($busy_view->{busy}, 1);
is($busy_view->{waiting}, 1);
is($busy_view->{attempts}, 2);
is($busy_view->{result}, 'pairing failed');
my $stale_lock = Plugins::Bluetooth::Registry::repair_view({
	info => '', result => '', lock_age => 1000, state => {}, now => 100,
});
ok(!defined $stale_lock, 'a stale lock is not a status');

my $voice_off = Plugins::Bluetooth::Registry::voice_settings({});
is($voice_off->{voice_enabled}, 0);
is($voice_off->{voice_url}, 'http://127.0.0.1:9000/plugins/Intelligence/ingest');
is($voice_off->{has_token}, 0);
ok(!exists $voice_off->{voice_token});

my $voice_saved = Plugins::Bluetooth::Registry::save_voice({}, {
	voice_enabled => 1,
	voice_url     => 'https://lms.example/plugins/Intelligence/ingest',
	voice_token   => 'super-secret-token',
});
ok($voice_saved->{ok});
is($voice_saved->{voice}{voice_enabled}, 1);
is($voice_saved->{voice}{voice_url}, 'https://lms.example/plugins/Intelligence/ingest');
is($voice_saved->{voice}{has_token}, 1);
ok(!exists $voice_saved->{voice}{voice_token});
is($voice_saved->{stored}{voice_token}, 'super-secret-token');
my $voice_blob = join ' ', map { $_ . '=' . $voice_saved->{voice}{$_} } keys %{ $voice_saved->{voice} };
unlike($voice_blob, qr/super-secret-token/);

my $voice_kept = Plugins::Bluetooth::Registry::save_voice($voice_saved->{stored}, {
	voice_enabled => 1,
	voice_url     => '',
	voice_token   => '   ',
});
ok($voice_kept->{ok});
is($voice_kept->{stored}{voice_token}, 'super-secret-token', 'a blank token field keeps the saved token');
is($voice_kept->{stored}{voice_url}, 'http://127.0.0.1:9000/plugins/Intelligence/ingest');
is($voice_kept->{voice}{has_token}, 1);

my $voice_cleared = Plugins::Bluetooth::Registry::save_voice($voice_kept->{stored}, {
	voice_enabled => 0,
	voice_url     => 'http://127.0.0.1:9000/plugins/Intelligence/ingest',
	voice_token   => '',
	clear_token   => 1,
});
ok($voice_cleared->{ok});
is($voice_cleared->{voice}{voice_enabled}, 0);
is($voice_cleared->{voice}{has_token}, 0);
is($voice_cleared->{stored}{voice_token}, '');
ok(!exists $voice_cleared->{voice}{voice_token});

ok(!Plugins::Bluetooth::Registry::save_voice({}, { voice_url => 'file:///tmp/clip.wav' })->{ok});
is(Plugins::Bluetooth::Registry::save_voice({}, { voice_url => 'ftp://example/ingest' })->{error}, 'bad_url');
ok(!Plugins::Bluetooth::Registry::save_voice({}, { voice_url => 'javascript:alert(1)' })->{ok});
ok(!Plugins::Bluetooth::Registry::save_voice({}, { voice_url => 'http://user:super-secret-token@127.0.0.1/ingest' })->{ok});
ok(!Plugins::Bluetooth::Registry::save_voice({}, { voice_url => 'http://127.0.0.1:9000/plugins/Intelligence/ingest?token=super-secret-token' })->{ok});
is(Plugins::Bluetooth::Registry::save_voice({}, { voice_token => "line\nbreak" })->{error}, 'bad_token');

my $voice_state = { bridges => [], devices => [], links => [] };
ok(Plugins::Bluetooth::Registry::add_device($voice_state, {
	id => 'AA:BB:CC:DD:EE:40', name => 'Voice Remote', role => 'remote', address => 'aa:bb:cc:dd:ee:40',
})->{ok});
ok(Plugins::Bluetooth::Registry::add_device($voice_state, {
	id => 'fire', name => 'Screen', role => 'input', address => 'AA:BB:CC:DD:EE:41',
})->{ok});
ok(Plugins::Bluetooth::Registry::attach($voice_state, {
	device_id => 'AA:BB:CC:DD:EE:40', player_id => 'D8:3A:DD:2F:25:CA',
})->{ok});
ok(Plugins::Bluetooth::Registry::attach($voice_state, {
	device_id => 'fire', player_id => 'salon',
})->{ok});
my $voice_cfg = Plugins::Bluetooth::Registry::voice_config($voice_saved->{stored}, $voice_state);
is($voice_cfg->{url}, 'https://lms.example/plugins/Intelligence/ingest');
is($voice_cfg->{players}{'AA:BB:CC:DD:EE:40'}, 'd8:3a:dd:2f:25:ca');
ok(!exists $voice_cfg->{players}{'AA:BB:CC:DD:EE:41'});
ok(!exists $voice_cfg->{token});
ok(!exists $voice_cfg->{voice_token});
is(join(',', sort keys %$voice_cfg), 'players,url');

done_testing;
