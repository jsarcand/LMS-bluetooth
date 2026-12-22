package Plugins::Bluetooth::Registry;

use strict;
use warnings;
use utf8;

# LMS is the registry. An input, a remote, or a sub points at one platine.
# Headphones and speakers are their own squeezelite platine: associating
# opens that endpoint, and dissociating closes it. Drift is the extra
# shift for a link. The bridge is not asked to play, pair, or write a
# subwoofer setting.

use constant BASE_LATENCY_MS => 200;
use constant MIN_BUFFER_MS   => 60;
use constant MAX_DELAY_MS    => 800;

my %ROLES = map { $_ => 1 } qw(input output remote subwoofer);

sub delay_ms {
	my ($drift) = @_;
	my $value = BASE_LATENCY_MS + int($drift || 0);
	$value = MIN_BUFFER_MS if $value < MIN_BUFFER_MS;
	$value = MAX_DELAY_MS if $value > MAX_DELAY_MS;
	return $value;
}

sub _clean_id {
	my ($id) = @_;
	return '' unless defined $id;
	$id =~ s/^\s+|\s+$//g;
	return '' if $id eq '' || $id =~ /\s/;
	return $id;
}

sub _index {
	my ($list, $key, $value) = @_;
	return undef unless $list && $value;
	for my $i (0 .. $#$list) {
		return $i if ($list->[$i]{$key} || '') eq $value;
	}
	return undef;
}

sub add_bridge {
	my ($state, $spec) = @_;
	my $id = _clean_id($spec->{id});
	my $host = $spec->{host} || '';
	$host =~ s/^\s+|\s+$//g;
	my $port = $spec->{port};
	$port = 8765 if !defined $port || $port eq '';
	return { ok => 0, error => 'bad_id' } unless $id;
	return { ok => 0, error => 'bad_host' } if $host eq '' || $host =~ /\s/;
	return { ok => 0, error => 'bad_port' } if $port !~ /^\d+$/ || $port < 1 || $port > 65535;

	my $bridges = $state->{bridges} ||= [];
	my $i = _index($bridges, 'id', $id);
	my $token = $spec->{token};
	if (defined $i) {
		my $row = $bridges->[$i];
		$row->{name} = $spec->{name} || $row->{name} || $id;
		$row->{host} = $host;
		$row->{port} = int($port);
		$row->{token} = $token if defined $token && $token ne '';
		return { ok => 1, bridge => _public_bridge($row) };
	}

	my $row = {
		id    => $id,
		name  => $spec->{name} || $id,
		host  => $host,
		port  => int($port),
		token => (defined $token ? $token : ''),
	};
	push @$bridges, $row;
	return { ok => 1, bridge => _public_bridge($row) };
}

sub remove_bridge {
	my ($state, $id) = @_;
	$id = _clean_id($id);
	my $bridges = $state->{bridges} || [];
	my $i = _index($bridges, 'id', $id);
	return { ok => 0, error => 'unknown_bridge' } unless defined $i;
	for my $device (@{ $state->{devices} || [] }) {
		return { ok => 0, error => 'bridge_in_use' } if ($device->{bridge_id} || '') eq $id;
	}
	splice @$bridges, $i, 1;
	return { ok => 1 };
}

sub add_device {
	my ($state, $spec) = @_;
	my $id = _clean_id($spec->{id});
	my $role = lc($spec->{role} || '');
	return { ok => 0, error => 'bad_id' } unless $id;
	return { ok => 0, error => 'bad_role' } unless $ROLES{$role};

	my $bridge_id = _clean_id($spec->{bridge_id});
	if ($bridge_id) {
		return { ok => 0, error => 'unknown_bridge' }
			unless defined _index($state->{bridges} || [], 'id', $bridge_id);
	}

	my $devices = $state->{devices} ||= [];
	return { ok => 0, error => 'duplicate_device' } if defined _index($devices, 'id', $id);

	my $address = $spec->{address} || '';
	$address =~ s/^\s+|\s+$//g;
	$address = uc $address if $address =~ /^[0-9a-f:]+$/i;

	my $sync = 'local';
	if ($bridge_id) {
		my $b = _index($state->{bridges} || [], 'id', $bridge_id);
		my $token = $state->{bridges}[$b]{token} || '';
		$sync = 'pending' if length $token;
	}

	my $device = {
		id          => $id,
		name        => ($spec->{name} || $id),
		role        => $role,
		address     => $address,
		profile     => ($spec->{profile} || ''),
		bridge_id   => $bridge_id,
		bridge_sync => $sync,
	};
	push @$devices, $device;
	if ($role eq 'output') {
		open_endpoint($state, $id);
		$device = $devices->[-1];
	}
	return { ok => 1, device => { %$device } };
}

sub remove_device {
	my ($state, $id) = @_;
	$id = _clean_id($id);
	my $devices = $state->{devices} || [];
	my $i = _index($devices, 'id', $id);
	return { ok => 0, error => 'unknown_device' } unless defined $i;
	my $device = $devices->[$i];
	splice @$devices, $i, 1;
	my $links = $state->{links} || [];
	@$links = grep { ($_->{device_id} || '') ne $id } @$links;
	$state->{links} = $links;
	return { ok => 1, device => { %$device } };
}

sub attach {
	my ($state, $spec) = @_;
	my $device_id = _clean_id($spec->{device_id});
	my $player_id = $spec->{player_id} || '';
	$player_id =~ s/^\s+|\s+$//g;
	$player_id = lc $player_id if $player_id =~ /^[0-9a-f:]+$/i;
	my $device_i = _index($state->{devices} || [], 'id', $device_id);
	return { ok => 0, error => 'unknown_device' } unless defined $device_i;
	# A headphone or speaker is its own platine. It is not linked to another one.
	return { ok => 0, error => 'endpoint' }
		if ($state->{devices}[$device_i]{role} || '') eq 'output';
	return { ok => 0, error => 'bad_player' } if $player_id eq '';

	my $drift = _drift($spec->{drift_ms});
	return $drift unless $drift->{ok};

	my $links = $state->{links} ||= [];
	for my $link (@$links) {
		if ($link->{device_id} eq $device_id && $link->{player_id} eq $player_id) {
			$link->{drift_ms} = $drift->{value};
			return { ok => 1, link => { %$link } };
		}
	}
	my $link = {
		device_id => $device_id,
		player_id => $player_id,
		drift_ms  => $drift->{value},
	};
	push @$links, $link;
	return { ok => 1, link => { %$link } };
}

sub detach {
	my ($state, $device_id, $player_id) = @_;
	$device_id = _clean_id($device_id);
	$player_id = lc($player_id || '');
	$player_id =~ s/^\s+|\s+$//g;
	my $links = $state->{links} || [];
	my $kept = [];
	my $found = 0;
	for my $link (@$links) {
		if ($link->{device_id} eq $device_id && lc($link->{player_id}) eq $player_id) {
			$found = 1;
			next;
		}
		push @$kept, $link;
	}
	return { ok => 0, error => 'unknown_link' } unless $found;
	$state->{links} = $kept;
	return { ok => 1 };
}

sub set_drift {
	my ($state, $device_id, $player_id, $drift_ms) = @_;
	$device_id = _clean_id($device_id);
	$player_id = lc($player_id || '');
	$player_id =~ s/^\s+|\s+$//g;
	my $drift = _drift($drift_ms);
	return $drift unless $drift->{ok};
	for my $link (@{ $state->{links} || [] }) {
		if ($link->{device_id} eq $device_id && lc($link->{player_id}) eq $player_id) {
			$link->{drift_ms} = $drift->{value};
			return { ok => 1, link => { %$link } };
		}
	}
	return { ok => 0, error => 'unknown_link' };
}

sub mark_sync {
	my ($state, $device_id, $sync) = @_;
	my $i = _index($state->{devices} || [], 'id', $device_id);
	return unless defined $i;
	$state->{devices}[$i]{bridge_sync} = $sync;
}

sub _drift {
	my ($value) = @_;
	$value = 0 if !defined $value || $value eq '';
	return { ok => 0, error => 'bad_drift' } unless $value =~ /^-?\d+$/;
	return { ok => 0, error => 'bad_drift' } if $value < -5000 || $value > 5000;
	return { ok => 1, value => int($value) };
}

sub _public_bridge {
	my ($row) = @_;
	return {
		id        => $row->{id},
		name      => $row->{name},
		host      => $row->{host},
		port      => $row->{port},
		has_token => ($row->{token} && length $row->{token}) ? 1 : 0,
	};
}

sub _plain {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/\e\[[0-9;]*m//g;
	return $text;
}

sub macs_from_scan {
	my ($text) = @_;
	my %mac;
	my $plain = _plain($text);
	while ($plain =~ /\[(?:NEW|CHG)\] Device ([0-9A-Fa-f:]{17})/g) {
		$mac{uc $1} = 1;
	}
	return [sort keys %mac];
}

sub rows_from_scan {
	my ($text) = @_;
	my %seen;
	for my $line (split /\n/, _plain($text)) {
		next unless $line =~ /\[NEW\] Device ([0-9A-Fa-f:]{17})\s+(.+?)\s*$/;
		my ($mac, $raw) = (uc $1, $2);
		next if $raw eq '' || $raw =~ /AdvertisementMonitor/;
		my $role = role_from_name($raw) || '';
		my $name = $raw;
		$name = $1 if $raw =~ /\|([^|]+)$/;
		$name =~ s/^\s+|\s+$//g;
		my $profile = '';
		if ($role eq 'subwoofer') {
			$profile = ($raw =~ /svs/i) ? 'svs' : 'anthem-sub';
		} elsif ($role eq 'remote') {
			$profile = remote_profile($raw);
		}
		$seen{$mac} = {
			id      => $mac,
			name    => $name || $raw,
			raw     => $raw,
			role    => $role,
			profile => $profile,
			address => $mac,
		};
	}
	return [sort { $a->{name} cmp $b->{name} } values %seen];
}

sub rows_from_paired {
	my ($text) = @_;
	my %seen;
	for my $line (split /\n/, _plain($text)) {
		next unless $line =~ /^Device ([0-9A-Fa-f:]{17})\s+(.+?)\s*$/;
		my ($mac, $raw) = (uc $1, $2);
		next if $raw =~ /^[0-9A-F]{2}(?:-[0-9A-F]{2}){5}$/;
		my $role = role_from_name($raw) || '';
		next unless $role;
		my $name = $raw;
		$name = $1 if $raw =~ /\|([^|]+)$/;
		$name =~ s/^\s+|\s+$//g;
		my $profile = '';
		if ($role eq 'subwoofer') {
			$profile = ($raw =~ /svs/i) ? 'svs' : 'anthem-sub';
		} elsif ($role eq 'input') {
			$profile = 'a2dp-input';
		} elsif ($role eq 'output') {
			$profile = 'a2dp-output';
		} elsif ($role eq 'remote') {
			$profile = remote_profile($raw);
		}
		$seen{$mac} = {
			id      => $mac,
			name    => $name || $raw,
			raw     => $raw,
			role    => $role,
			profile => $profile,
			address => $mac,
		};
	}
	return [sort { $a->{name} cmp $b->{name} } values %seen];
}

sub adopt_subs {
	my ($state, $rows) = @_;
	my @added;
	for my $row (@{ $rows || [] }) {
		next unless ($row->{role} || '') eq 'subwoofer';
		my $known = 0;
		for my $device (@{ $state->{devices} || [] }) {
			my $address = uc($device->{address} || '');
			my $id = uc($device->{id} || '');
			$known = 1 if $address eq $row->{address} || $id eq $row->{id};
		}
		next if $known;
		my $result = add_device($state, $row);
		push @added, $row if $result->{ok};
	}
	return \@added;
}

sub adopt_paired {
	my ($state, $rows, $skip) = @_;
	my @added;
	for my $row (@{ $rows || [] }) {
		next unless $row->{role};
		my $mac = uc($row->{address} || $row->{id} || '');
		# A device just removed in the UI can still be in a stale paired file.
		next if $skip && $mac && $skip->{$mac};
		my $known = 0;
		for my $device (@{ $state->{devices} || [] }) {
			my $address = uc($device->{address} || '');
			my $id = uc($device->{id} || '');
			$known = 1 if $address eq $row->{address} || $id eq $row->{id};
		}
		next if $known;
		my $result = add_device($state, $row);
		push @added, $row if $result->{ok};
	}
	return \@added;
}

# Why a cached bluetoothctl info or connect log needs a new link key.
# '' when the text is only "not connected": headphones stay asleep.
sub repair_reason {
	my ($text) = @_;
	$text = _plain($text);
	return '' if $text eq '';
	return 'key_missing' if $text =~ /br-connection-key-missing/i;
	return 'auth_failed' if $text =~ /AuthenticationFailed|Authentication Failed|org\.bluez\.Error\.AuthenticationFailed/i;
	return 'auth_rejected' if $text =~ /AuthenticationRejected|Authentication Rejected|org\.bluez\.Error\.AuthenticationRejected/i;
	return 'auth_canceled' if $text =~ /AuthenticationCanceled|AuthenticationCancelled|Authentication Canceled|Authentication Cancelled/i;
	return 'not_available' if $text =~ /Device\s+[0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5}\s+not available/i;
	return 'unpaired' if $text =~ /(?:^|\n)\s*Paired:\s*no\b/i;
	return '';
}

sub paired_yes {
	my ($text) = @_;
	$text = _plain($text);
	return $text =~ /(?:^|\n)\s*Paired:\s*yes\b/i ? 1 : 0;
}

sub connected_yes {
	my ($text) = @_;
	$text = _plain($text);
	return $text =~ /(?:^|\n)\s*Connected:\s*yes\b/i ? 1 : 0;
}

# $until is the epoch written in a removed marker. Still blocking when it is ahead of $now.
sub removed_pending {
	my ($until, $now) = @_;
	return 0 unless defined $until;
	$until =~ s/\s+\z//;
	return 0 unless $until =~ /^\d+$/;
	$now = time() unless defined $now;
	return $until > $now ? 1 : 0;
}

# Drop one MAC from a "bluetoothctl devices Paired" snapshot.
sub without_paired_mac {
	my ($text, $mac) = @_;
	$mac = uc($mac || '');
	$text = '' unless defined $text;
	return $text unless $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
	my @keep;
	for my $line (split /\n/, $text) {
		next if index(uc($line), $mac) >= 0;
		push @keep, $line;
	}
	return @keep ? join("\n", @keep) . "\n" : '';
}

use constant REPAIR_MAX_ATTEMPTS => 2;
use constant REPAIR_COOLDOWN_SECS => 600;

# One automatic re-pair decision. The caller runs the shell script, if at all.
# A paired headphone that is merely disconnected (no key or auth error) is 'none'.
# action is repair, reset (seen healthy), or none.
sub repair_decision {
	my ($in) = @_;
	$in ||= {};
	my $now = defined $in->{now} ? $in->{now} : time();
	my $attempts = $in->{attempts} || 0;
	my $cooldown = $in->{cooldown_until} || 0;
	my $seen = $in->{seen_log_mtime} || 0;
	my $info = defined $in->{info} ? $in->{info} : '';
	my $clog = defined $in->{connect_log} ? $in->{connect_log} : '';
	my $log_mtime = $in->{connect_log_mtime} || 0;
	my $issued = $in->{connect_issued} || 0;
	# Missing info_mtime means the caller already decided the snapshot is current.
	my $info_fresh = 1;
	if (exists $in->{info_mtime}) {
		my $info_mtime = $in->{info_mtime} || 0;
		$info_fresh = $info_mtime && $now >= $info_mtime && ($now - $info_mtime) <= 45;
	}

	my $answer = sub {
		return {
			action => $_[0],
			reason => $_[1] || '',
			attempts => $_[2] || 0,
			cooldown_until => $_[3] || 0,
			seen_log_mtime => $_[4] || 0,
		};
	};

	# The connect file is still the previous attempt until bluetoothctl rewrites it.
	if ($issued && (!$log_mtime || $log_mtime < $issued)) {
		$clog = '';
	}
	my $log_reason = repair_reason($clog);
	$log_reason = '' if $log_reason eq 'unpaired' || $log_reason eq 'not_available';
	my $log_new = $log_reason && $log_mtime && $log_mtime != $seen;

	if ($info_fresh && paired_yes($info) && connected_yes($info)) {
		my $seen_now = $seen;
		$seen_now = $log_mtime if $log_mtime > $seen_now;
		return $answer->('reset', '', 0, 0, $seen_now);
	}

	my $reason = $info_fresh ? repair_reason($info) : '';
	my $have_info = $info_fresh && $info =~ /\S/;
	my $fresh = $issued && $log_mtime && $log_mtime >= $issued;
	# A connect this process just ran is always eligible. A leftover log is
	# eligible once, and only for a day, so an old failure cannot unpair a
	# headphone that is merely off.
	my $log_recent = $log_mtime && $now >= $log_mtime && ($now - $log_mtime) <= 86400;
	if (!$reason && $log_new && ($fresh || ($have_info && $log_recent))) {
		$reason = $log_reason;
	}

	if ($cooldown && $now < $cooldown) {
		return $answer->('none', $reason, $attempts, $cooldown, $seen);
	}
	if ($cooldown && $now >= $cooldown) {
		$cooldown = 0;
		$attempts = 0;
	}
	if (!$reason) {
		return $answer->('none', '', $attempts, $cooldown, $seen);
	}
	if ($in->{locked}) {
		return $answer->('none', $reason, $attempts, $cooldown, $seen);
	}
	if ($attempts >= REPAIR_MAX_ATTEMPTS) {
		return $answer->('none', $reason, $attempts, $now + REPAIR_COOLDOWN_SECS, $seen);
	}

	my $seen_now = $seen;
	$seen_now = $log_mtime if $log_new && $log_mtime > $seen_now;
	return $answer->('repair', $reason, $attempts + 1, 0, $seen_now);
}

sub _shell_paths {
	my ($mac, $bin) = @_;
	$mac = uc($mac || '');
	return unless $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
	$bin = 'bluetoothctl' unless defined $bin && $bin ne '';
	return if $bin =~ /[^A-Za-z0-9_.:\/-]/;
	return ($mac, $bin);
}

# One background re-pair. Empty unless the MAC and bluetoothctl path are safe to embed.
sub repair_script {
	my ($opt) = @_;
	$opt ||= {};
	my ($mac, $bin) = _shell_paths($opt->{mac}, $opt->{bin});
	return '' unless $mac;
	my $kind = ($opt->{kind} || '') eq 'headphone' ? 'headphone' : 'speaker';
	my $reason = $opt->{reason} || 'unknown';
	$reason = 'unknown' unless $reason =~ /^[A-Za-z0-9_]+$/;
	my $log = "/tmp/lyrion-bt-repair-$mac.log";
	my $lock = "/tmp/lyrion-bt-repair-$mac.lock";
	my $marker = "/tmp/lyrion-bt-removed-$mac";
	my $conn = "/tmp/lyrion-bt-conn-$mac.txt";
	my $result = "/tmp/lyrion-bt-repair-$mac.result";
	my $script = <<'SH';
BIN="@@BIN@@"
MAC="@@MAC@@"
LOG="@@LOG@@"
LOCK="@@LOCK@@"
MARKER="@@MARKER@@"
CONN="@@CONN@@"
KIND="@@KIND@@"
REASON="@@REASON@@"
RESULT="@@RESULT@@"
say() {
	printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG"
}
cancelled() {
	[ -f "$MARKER" ] || return 1
	exp=$(tr -cd '0-9' < "$MARKER")
	[ -n "$exp" ] || return 1
	[ "$exp" -gt "$(date +%s)" ]
}
stop_if_removed() {
	if cancelled; then
		say "repair cancelled; device was removed"
		"$BIN" --timeout 8 remove "$MAC" >> "$LOG" 2>&1
		exit 0
	fi
}
trap 'rm -f "$LOCK"' EXIT
say "repair start reason=$REASON"
# An add asks BlueZ. A missing cache must not unpair a device that is already paired.
if [ "$REASON" = "add" ]; then
	say "step info"
	info=$("$BIN" --timeout 3 info "$MAC" 2>&1)
	printf '%s\n' "$info" >> "$LOG"
	if printf '%s\n' "$info" | grep -q "Paired:[[:space:]]*yes"; then
		say "already paired"
		printf '%s\n' "$info" > "$CONN"
		printf '%s\n' "already paired" > "$RESULT"
		exit 0
	fi
fi
if [ "$KIND" = "headphone" ]; then
	say "headphones must be in pairing mode for a new link key"
fi
stop_if_removed
if [ "$REASON" != "add" ]; then
	say "step remove"
	"$BIN" --timeout 8 remove "$MAC" >> "$LOG" 2>&1
	stop_if_removed
fi
say "step scan"
"$BIN" --timeout 10 scan bredr >> "$LOG" 2>&1
say "step scan off"
"$BIN" --timeout 3 scan off >> "$LOG" 2>&1
stop_if_removed
say "step pair"
"$BIN" --timeout 30 pair "$MAC" >> "$LOG" 2>&1
say "step trust"
"$BIN" --timeout 8 trust "$MAC" >> "$LOG" 2>&1
stop_if_removed
say "step connect"
"$BIN" --timeout 15 connect "$MAC" >> "$LOG" 2>&1
say "step verify"
info=$("$BIN" --timeout 5 info "$MAC" 2>&1)
printf '%s\n' "$info" >> "$LOG"
printf '%s\n' "$info" > "$CONN"
if printf '%s\n' "$info" | grep -q "Paired:[[:space:]]*yes"; then
	say "paired yes"
	if [ -x /usr/bin/filetool.sh ]; then
		ft=/usr/bin/filetool.sh
	elif [ -x /usr/local/bin/filetool.sh ]; then
		ft=/usr/local/bin/filetool.sh
	else
		ft=filetool.sh
	fi
	say "step backup $ft"
	if [ -x /usr/bin/timeout ]; then
		/usr/bin/timeout 60 sudo -n "$ft" -b >> "$LOG" 2>&1
	else
		sudo -n "$ft" -b >> "$LOG" 2>&1
	fi
	if [ "$?" -eq 0 ]; then
		say "backup ok"
		printf '%s\n' "backup ok" > "$RESULT"
	else
		say "backup failed; run sudo filetool.sh -b"
		printf '%s\n' "backup failed; run sudo filetool.sh -b" > "$RESULT"
	fi
else
	say "pairing failed"
	printf '%s\n' "pairing failed" > "$RESULT"
	if [ "$KIND" = "headphone" ]; then
		say "put the headphones in pairing mode. They do not pair while only powered on."
	else
		say "put the device in pairing mode and retry"
	fi
fi
say "repair end"
SH
	$script =~ s/\@\@BIN\@\@/$bin/g;
	$script =~ s/\@\@MAC\@\@/$mac/g;
	$script =~ s/\@\@LOG\@\@/$log/g;
	$script =~ s/\@\@LOCK\@\@/$lock/g;
	$script =~ s/\@\@MARKER\@\@/$marker/g;
	$script =~ s/\@\@CONN\@\@/$conn/g;
	$script =~ s/\@\@KIND\@\@/$kind/g;
	$script =~ s/\@\@REASON\@\@/$reason/g;
	$script =~ s/\@\@RESULT\@\@/$result/g;
	return $script;
}

# bluetoothctl remove for one local output, then refresh the paired snapshot.
sub remove_script {
	my ($opt) = @_;
	$opt ||= {};
	my ($mac, $bin) = _shell_paths($opt->{mac}, $opt->{bin});
	return '' unless $mac;
	my $log = "/tmp/lyrion-bt-remove-$mac.log";
	my $next = '/tmp/lyrion-bt-paired.next';
	my $paired = '/tmp/lyrion-bt-paired.txt';
	my $script = <<'SH';
BIN="@@BIN@@"
MAC="@@MAC@@"
LOG="@@LOG@@"
NEXT="@@NEXT@@"
PAIRED="@@PAIRED@@"
say() {
	printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG"
}
: > "$LOG"
say "remove start"
"$BIN" --timeout 8 remove "$MAC" >> "$LOG" 2>&1
say "remove done"
"$BIN" --timeout 2 devices Paired > "$NEXT" 2>&1
if grep -q "Device " "$NEXT"; then
	mv -f "$NEXT" "$PAIRED"
	say "paired list refreshed"
elif grep -q "Failed" "$NEXT"; then
	say "paired list refresh failed"
	rm -f "$NEXT"
else
	mv -f "$NEXT" "$PAIRED"
	say "paired list refreshed"
fi
SH
	$script =~ s/\@\@BIN\@\@/$bin/g;
	$script =~ s/\@\@MAC\@\@/$mac/g;
	$script =~ s/\@\@LOG\@\@/$log/g;
	$script =~ s/\@\@NEXT\@\@/$next/g;
	$script =~ s/\@\@PAIRED\@\@/$paired/g;
	return $script;
}

# Handheld remote profile id. '' for a remote we do not know yet, or for
# anything that is not a remote. The Fire TV stick has no "remote" in its name.
sub remote_profile {
	my ($name) = @_;
	my $folded = lc($name || '');
	return 'g20s' if $folded =~ /g20s/;
	return '' unless $folded =~ /remote|telecommande|télécommande/;
	return 'xiaomi' if $folded =~ /xiaomi|mi box/;
	return 'firetv' if $folded =~ /fire\s?tv|firetv|amazon/;
	return '';
}

sub role_from_name {
	my ($name) = @_;
	my $folded = lc($name || '');
	return 'subwoofer' if $folded =~ /dynamo|abyss|defiance|^s23|\bsvs\b/;
	return 'remote' if $folded =~ /remote|telecommande|télécommande|g20s/;
	return 'input' if $folded =~ /fire\s?tv|firestick|apple tv|shield tv|chromecast/;
	return 'output' if $folded =~ /headphone|headset|airpod|earpod|earbud|buds|casque|oreillette|écouteur|ecouteur|h\.ear|speaker|enceinte|soundbar|haut-parleur|barre de son/;
	return '';
}

# headphone, speaker, or '' when the name does not say which.
sub output_kind {
	my ($name) = @_;
	my $folded = lc($name || '');
	return 'headphone' if $folded =~ /headphone|headset|airpod|earpod|earbud|buds|casque|oreillette|écouteur|ecouteur|h\.ear/;
	return 'speaker' if $folded =~ /speaker|enceinte|soundbar|haut-parleur|haut parleur|barre de son/;
	return '';
}

# Local headphone or speaker. Empty for a sub, a remote, an input, a bridged
# device, or anything without a Bluetooth address. Re-pair stays off those.
sub output_local_mac {
	my ($device) = @_;
	return '' unless $device && ref $device eq 'HASH';
	return '' unless ($device->{role} || '') eq 'output';
	return '' if $device->{bridge_id};
	my $mac = uc($device->{address} || '');
	$mac = uc($device->{id} || '') if $mac !~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
	return '' unless $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
	return $mac;
}

# Stable slimproto MAC for one Bluetooth device. Locally administered,
# unicast, and different from the radio address.
sub player_mac {
	my ($address) = @_;
	my $mac = uc($address || '');
	return '' unless $mac =~ /^([0-9A-F]{2}):([0-9A-F]{2}):([0-9A-F]{2}):([0-9A-F]{2}):([0-9A-F]{2}):([0-9A-F]{2})$/;
	my @b = map { hex $_ } ($1, $2, $3, $4, $5, $6);
	$b[0] = ($b[0] | 0x02) & 0xFE;
	my $next = sprintf('%02X:%02X:%02X:%02X:%02X:%02X', @b);
	if ($next eq $mac) {
		$b[1] ^= 0x01;
		$next = sprintf('%02X:%02X:%02X:%02X:%02X:%02X', @b);
	}
	return lc $next;
}

sub _find_device {
	my ($state, $id) = @_;
	$id = _clean_id($id);
	return unless $id;
	my $i = _index($state->{devices} || [], 'id', $id);
	return unless defined $i;
	return $state->{devices}[$i];
}

sub _drop_links {
	my ($state, $id) = @_;
	my $links = $state->{links} || [];
	@$links = grep { ($_->{device_id} || '') ne $id } @$links;
	$state->{links} = $links;
}

# Associating an output creates its squeezelite endpoint.
# A closed endpoint (endpoint 0) stays closed until this is called again.
sub open_endpoint {
	my ($state, $id) = @_;
	my $device = _find_device($state, $id);
	return { ok => 0, error => 'unknown_device' } unless $device;
	return { ok => 0, error => 'bad_role' } unless ($device->{role} || '') eq 'output';
	my $address = uc($device->{address} || '');
	return { ok => 0, error => 'bad_id' } unless $address =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
	my $kind = output_kind($device->{name});
	$kind = 'speaker' if $kind eq '';
	$device->{kind} = $kind;
	if ($kind eq 'headphone' || ($device->{wake} || '') !~ /^(?:follow|always)$/) {
		$device->{wake} = 'follow';
	}
	$device->{player_id} = player_mac($address);
	$device->{endpoint} = 1;
	$device->{profile} = 'a2dp-output' unless $device->{profile};
	_drop_links($state, $device->{id});
	return { ok => 1, device => { %$device } };
}

# Dissociating closes the endpoint. The device stays listed.
sub close_endpoint {
	my ($state, $id) = @_;
	my $device = _find_device($state, $id);
	return { ok => 0, error => 'unknown_device' } unless $device;
	return { ok => 0, error => 'bad_role' } unless ($device->{role} || '') eq 'output';
	$device->{endpoint} = 0;
	_drop_links($state, $device->{id});
	return { ok => 1, device => { %$device } };
}

# Speakers that power on when the link comes up keep a platine.
# Headphones cannot be woken that way, so they stay follow.
sub set_wake {
	my ($state, $id, $wake) = @_;
	$wake = lc($wake || '');
	return { ok => 0, error => 'bad_role' } unless $wake eq 'follow' || $wake eq 'always';
	my $device = _find_device($state, $id);
	return { ok => 0, error => 'unknown_device' } unless $device;
	return { ok => 0, error => 'bad_role' } unless ($device->{role} || '') eq 'output';
	return { ok => 0, error => 'unknown_link' } unless $device->{endpoint};
	return { ok => 0, error => 'bad_role' } if ($device->{kind} || '') eq 'headphone' && $wake eq 'always';
	$device->{wake} = $wake;
	$device->{wake} = 'follow' if ($device->{kind} || '') eq 'headphone';
	return { ok => 1, device => { %$device } };
}

# Outputs that have never been dissociated become an endpoint.
# endpoint 0 is an explicit close and is left alone.
sub ensure_endpoints {
	my ($state) = @_;
	my @opened;
	for my $device (@{ $state->{devices} || [] }) {
		next unless $device && ($device->{role} || '') eq 'output';
		next if defined $device->{endpoint} && !$device->{endpoint};
		next if $device->{endpoint};
		my $result = open_endpoint($state, $device->{id});
		push @opened, $device->{id} if $result->{ok};
	}
	return \@opened;
}

# What the output process should be doing.
# follow: the platine exists only while the device is connected.
# always: the platine stays up. Powering it on connects the speaker,
# which is what wakes a speaker that turns on when the link opens.
# powering it off disconnects that speaker.
sub endpoint_plan {
	my ($device, $connected, $powered) = @_;
	my $idle = { run => 0, output => '', connect => 0, disconnect => 0 };
	return $idle unless $device && $device->{endpoint} && ($device->{role} || '') eq 'output';
	return $idle unless $device->{player_id};
	my $up = $connected ? 1 : 0;
	my $wake = ($device->{kind} || '') eq 'headphone' ? 'follow' : ($device->{wake} || 'follow');
	if ($wake eq 'always') {
		my $on = $powered ? 1 : 0;
		return {
			run        => 1,
			output     => ($on && $up) ? 'bluealsa' : 'null',
			connect    => ($on && !$up) ? 1 : 0,
			disconnect => (!$on && $up) ? 1 : 0,
		};
	}
	return $idle unless $up;
	return { run => 1, output => 'bluealsa', connect => 0, disconnect => 0 };
}

# Same shape as bluetooth/squeezelite.py. Returned, not started here.
sub squeezelite_argv {
	my ($device, $output) = @_;
	return unless $device && $device->{player_id} && $device->{name};
	my $alsa;
	if (($output || '') eq 'bluealsa') {
		my $mac = uc($device->{address} || '');
		return unless $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
		$alsa = "bluealsa:DEV=$mac,PROFILE=a2dp";
	} elsif (($output || '') eq 'null') {
		$alsa = 'null';
	} else {
		return;
	}
	my $model = ($device->{kind} || '') eq 'headphone' ? 'bluetooth-headphone' : 'bluetooth-speaker';
	return [
		'/usr/local/bin/squeezelite',
		'-n', $device->{name},
		'-m', $device->{player_id},
		'-o', $alsa,
		'-a', '80:4::1',
		'-b', '20000:10000',
		'-r', '44100-48000',
		'-M', $model,
		'-s', '127.0.0.1',
	];
}

sub cards {
	my ($state, $names, $live) = @_;
	$names ||= {};
	$live ||= {};
	my $view = view($state);
	my %card;
	my @order;
	for my $device (@{ $view->{devices} }) {
		$card{$device->{id}} = {
			id        => $device->{id},
			name      => $device->{name},
			role      => $device->{role},
			rows      => [],
			endpoint  => $device->{endpoint} ? 1 : 0,
			kind      => $device->{kind} || '',
			wake      => $device->{wake} || '',
			connected => $live->{$device->{id}} ? 1 : 0,
		};
		push @order, $device->{id};
	}
	for my $link (@{ $view->{links} }) {
		my $item = $card{$link->{device_id}} or next;
		my $pid = $link->{player_id};
		my $name = $names->{lc $pid} || $names->{$pid} || '';
		my $drift = $link->{drift_ms} || 0;
		push @{ $item->{rows} }, {
			player_id     => $pid,
			player_name   => $name,
			drift_ms      => $link->{drift_ms},
			drift_amount  => abs($drift),
			timing        => $link->{timing},
			apart         => $link->{apart},
		};
	}
	return [ map { $card{$_} } @order ];
}

# What one player sees outside the Material skin.
# play: inputs linked to that player. settings: every linked device.
sub player_menu {
	my ($cards, $player_id) = @_;
	my $want = lc($player_id || '');
	my @play;
	my @settings;
	return { play => \@play, settings => \@settings } if $want eq '';
	for my $card (@{ $cards || [] }) {
		next unless $card && $card->{id};
		my $linked;
		for my $row (@{ $card->{rows} || [] }) {
			next unless $row && lc($row->{player_id} || '') eq $want;
			$linked = $row;
			last;
		}
		next unless $linked;
		if (($card->{role} || '') eq 'input') {
			push @play, {
				id     => $card->{id},
				name   => $card->{name} || $card->{id},
				active => $linked->{active} ? 1 : 0,
			};
		}
		push @settings, {
			id        => $card->{id},
			name      => $card->{name} || $card->{id},
			role      => $card->{role} || '',
			drift_ms  => defined $linked->{drift_ms} ? $linked->{drift_ms} : 0,
			player_id => $linked->{player_id},
		};
	}
	return { play => \@play, settings => \@settings };
}

sub _lip_sync {
	my ($role) = @_;
	return $role eq 'input' || $role eq 'output';
}

sub view {
	my ($state) = @_;
	my $devices = $state->{devices} || [];
	my %groups;
	for my $link (@{ $state->{links} || [] }) {
		push @{ $groups{$link->{device_id}} }, $link;
	}

	my @links;
	for my $device (@$devices) {
		my $group = $groups{$device->{id}} || [];
		my $master_delay;
		if (_lip_sync($device->{role}) && @$group) {
			$master_delay = delay_ms($group->[0]{drift_ms});
		}
		for my $link (@$group) {
			my $lip = _lip_sync($device->{role});
			my $delay = $lip ? delay_ms($link->{drift_ms}) : undef;
			push @links, {
				device_id   => $device->{id},
				device_name => $device->{name},
				role        => $device->{role},
				player_id   => $link->{player_id},
				drift_ms    => $link->{drift_ms},
				delay_ms    => $delay,
				timing      => $lip ? 'lip-sync' : 'stored',
				apart       => ($lip && defined $master_delay && $delay != $master_delay) ? 1 : 0,
			};
		}
	}

	my @device_rows;
	for my $device (@$devices) {
		my $bridge = undef;
		if ($device->{bridge_id}) {
			my $i = _index($state->{bridges} || [], 'id', $device->{bridge_id});
			$bridge = _public_bridge($state->{bridges}[$i]) if defined $i;
		}
		push @device_rows, {
			id          => $device->{id},
			name        => $device->{name},
			role        => $device->{role},
			address     => $device->{address} || '',
			profile     => $device->{profile} || '',
			bridge_id   => $device->{bridge_id} || '',
			bridge_name => $bridge ? $bridge->{name} : '',
			bridge_sync => $device->{bridge_sync} || 'local',
			endpoint    => $device->{endpoint} ? 1 : 0,
			kind        => $device->{kind} || '',
			wake        => $device->{wake} || '',
			player_id   => $device->{player_id} || '',
		};
	}

	my @bridges = map { _public_bridge($_) } @{ $state->{bridges} || [] };
	return {
		bridges => \@bridges,
		devices => \@device_rows,
		links   => \@links,
	};
}

# Change the address, profile, or bridge of a device that is already listed.
# An empty address or bridge clears that field. The returned device has no token.
sub update_device {
	my ($state, $spec) = @_;
	$spec = {} unless ref $spec eq 'HASH';
	my $device = _find_device($state, $spec->{id} || $spec->{device_id});
	return { ok => 0, error => 'unknown_device' } unless $device;
	my $address_changed = 0;

	if (exists $spec->{address} && defined $spec->{address}) {
		my $address = $spec->{address};
		$address =~ s/^\s+|\s+$//g;
		if ($address eq '') {
			$address_changed = ($device->{address} || '') ne '' ? 1 : 0;
			$device->{address} = '';
		}
		elsif ($address =~ /^[0-9a-f:]+$/i) {
			$address = uc $address;
			return { ok => 0, error => 'bad_address' }
				unless $address =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
			$address_changed = uc($device->{address} || '') ne $address ? 1 : 0;
			$device->{address} = $address;
		}
		else {
			return { ok => 0, error => 'bad_address' };
		}
	}

	if (exists $spec->{profile} && defined $spec->{profile}) {
		my $profile = $spec->{profile};
		$profile =~ s/^\s+|\s+$//g;
		return { ok => 0, error => 'bad_profile' }
			if $profile ne '' && $profile !~ /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
		$device->{profile} = $profile;
	}

	if (exists $spec->{bridge_id} && defined $spec->{bridge_id}) {
		my $raw = $spec->{bridge_id};
		$raw =~ s/^\s+|\s+$//g;
		return { ok => 0, error => 'bad_id' } if $raw ne '' && $raw =~ /\s/;
		my $bridge_id = _clean_id($spec->{bridge_id});
		if ($bridge_id) {
			my $b = _index($state->{bridges} || [], 'id', $bridge_id);
			return { ok => 0, error => 'unknown_bridge' } unless defined $b;
			my $token = $state->{bridges}[$b]{token} || '';
			$device->{bridge_sync} = length($token) ? 'pending' : ($device->{bridge_sync} || 'local');
		}
		else {
			$device->{bridge_sync} = 'local';
		}
		$device->{bridge_id} = $bridge_id;
	}

	if ($address_changed && ($device->{role} || '') eq 'output' && $device->{endpoint}) {
		my $address = uc($device->{address} || '');
		if ($address =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/) {
			$device->{player_id} = player_mac($address);
			my $kind = output_kind($device->{name});
			$device->{kind} = $kind if $kind ne '';
		}
	}

	return {
		ok => 1,
		device => { %$device },
		address_changed => $address_changed,
	};
}

# Pairing status from text that was already read. This does not write a file,
# start a repair, or touch a subwoofer.
sub repair_view {
	my ($info) = @_;
	$info = {} unless ref $info eq 'HASH';
	my $text = defined $info->{info} ? $info->{info} : '';
	my $result = defined $info->{result} ? $info->{result} : '';
	$result =~ s/\s+/ /g;
	$result =~ s/^\s+|\s+$//g;
	$result = substr($result, 0, 160) if length $result > 160;
	my $state = ref $info->{state} eq 'HASH' ? $info->{state} : {};
	my $now = defined $info->{now} ? $info->{now} : 0;
	my $lock_age = $info->{lock_age};
	my $busy = (defined $lock_age && $lock_age =~ /^\d+$/ && $lock_age <= 180) ? 1 : 0;
	my $attempts = int($state->{attempts} || 0);
	my $cooldown = int($state->{cooldown_until} || 0);
	my $waiting = ($cooldown > $now) ? 1 : 0;
	my $reason = repair_reason($text);
	my $known = ($text =~ /Paired:\s*(?:yes|no)/i || $text =~ /Connected:\s*(?:yes|no)/i) ? 1 : 0;
	return undef unless $result ne '' || $busy || $attempts > 0 || $waiting || $known || $reason ne '';
	return {
		busy      => $busy,
		result    => $result,
		attempts  => $attempts,
		waiting   => $waiting,
		paired    => paired_yes($text) ? 1 : 0,
		connected => connected_yes($text) ? 1 : 0,
		reason    => $reason,
		known     => $known,
	};
}

use constant VOICE_URL_DEFAULT => 'http://127.0.0.1:9000/plugins/Intelligence/ingest';

sub voice_url_default { VOICE_URL_DEFAULT }

sub _voice_flag {
	my ($value) = @_;
	return 0 unless defined $value;
	return 0 if !ref($value) && ($value eq '' || $value eq '0' || $value eq 'off' || $value eq 'false');
	return 0 if ref $value;
	return 1;
}

sub _voice_mac {
	my ($value) = @_;
	return '' unless defined $value && !ref $value;
	my $mac = uc $value;
	$mac =~ s/^\s+|\s+$//g;
	return '' unless $mac =~ /^(?:[0-9A-F]{2}:){5}[0-9A-F]{2}$/;
	return $mac;
}

# http or https only. A blank value is the local Intelligence ingest.
# Userinfo is refused so a token is not stored inside the address.
sub _voice_url {
	my ($url) = @_;
	$url = '' unless defined $url && !ref $url;
	$url =~ s/^\s+|\s+$//g;
	$url = VOICE_URL_DEFAULT if $url eq '';
	return { ok => 0, error => 'bad_url' } if length($url) > 500;
	return { ok => 0, error => 'bad_url' } if $url =~ /[\s\x00-\x1f]/;
	return { ok => 0, error => 'bad_url' } if $url =~ /[?#]/;
	return { ok => 0, error => 'bad_url' } unless $url =~ m{\Ahttps?://}i;
	$url =~ s{\A(https?):}{lc($1) . ':'}ie;
	return { ok => 0, error => 'bad_url' } if $url =~ m{\Ahttps?://[^/?\#]*@}i;
	return { ok => 0, error => 'bad_url' }
		unless $url =~ m{\Ahttps?://(?:\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._-]+)(?::\d+)?(?:/[A-Za-z0-9._~!$&'()*+,;=:@%/-]*)?\z};
	return { ok => 1, url => $url };
}

# What the settings page may show. The token itself is never included.
sub voice_settings {
	my ($stored) = @_;
	$stored = {} unless ref $stored eq 'HASH';
	my $url = $stored->{voice_url};
	$url = '' unless defined $url && !ref $url;
	$url =~ s/^\s+|\s+$//g;
	$url = VOICE_URL_DEFAULT if $url eq '';
	my $token = $stored->{voice_token};
	$token = '' unless defined $token && !ref $token;
	return {
		voice_enabled => _voice_flag($stored->{voice_enabled}),
		voice_url     => $url,
		has_token     => (length $token) ? 1 : 0,
	};
}

# Keep the previous token when the field is blank. A non-empty field replaces
# it. clear_token drops it only when the field is blank. The public view has
# has_token and never the token.
sub save_voice {
	my ($stored, $fields) = @_;
	$stored = {} unless ref $stored eq 'HASH';
	$fields = {} unless ref $fields eq 'HASH';
	my $checked = _voice_url($fields->{voice_url});
	return $checked unless $checked->{ok};

	my $token = $stored->{voice_token};
	$token = '' unless defined $token && !ref $token;
	my $incoming = $fields->{voice_token};
	$incoming = '' unless defined $incoming && !ref $incoming;
	$incoming =~ s/^\s+|\s+$//g;
	if ($incoming ne '') {
		return { ok => 0, error => 'bad_token' }
			if $incoming =~ /[\r\n\x00]/ || length($incoming) > 256;
		$token = $incoming;
	}
	elsif (_voice_flag($fields->{clear_token})) {
		$token = '';
	}

	my $next = {
		voice_enabled => _voice_flag($fields->{voice_enabled}),
		voice_url     => $checked->{url},
		voice_token   => $token,
	};
	return {
		ok     => 1,
		stored => $next,
		voice  => voice_settings($next),
	};
}

# Remote address to the platine it is linked to. The first link wins.
# Inputs, outputs, and subs are not voice sources.
sub voice_players {
	my ($state) = @_;
	$state = {} unless ref $state eq 'HASH';
	my %mac_for;
	for my $device (@{ $state->{devices} || [] }) {
		next unless $device && ($device->{role} || '') eq 'remote';
		my $mac = _voice_mac($device->{address}) || _voice_mac($device->{id});
		next if $mac eq '' || !defined $device->{id};
		$mac_for{$device->{id}} = $mac;
	}
	my %players;
	for my $link (@{ $state->{links} || [] }) {
		next unless $link;
		my $mac = $mac_for{$link->{device_id} || ''} or next;
		next if exists $players{$mac};
		my $player = $link->{player_id};
		$player = '' unless defined $player && !ref $player;
		$player =~ s/^\s+|\s+$//g;
		next if $player eq '';
		$players{$mac} = $player;
	}
	return \%players;
}

# File the helper reads. It has the address and the platine map, never a token.
sub voice_config {
	my ($stored, $state) = @_;
	my $view = voice_settings($stored);
	return {
		url     => $view->{voice_url},
		players => voice_players($state),
	};
}

1;
