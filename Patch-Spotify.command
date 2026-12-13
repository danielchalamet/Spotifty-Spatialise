#!/bin/bash
set -euo pipefail

app=
mode=menu

fail() { printf '%s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --app) [[ $# -ge 2 ]] || fail 'Missing app path.'; app="$2"; shift ;;
        --patch) mode=patch ;;
        --rollback) mode=rollback ;;
        --check) mode=check ;;
        --help) printf 'Usage: %s [--patch|--rollback|--check] [--app /path/Spotify.app]\n' "$0"; exit 0 ;;
        *) fail "Unknown option: $1" ;;
    esac
    shift
done

[[ "$(/usr/bin/uname -m)" == arm64 ]] || fail 'Run this patcher natively on an Apple silicon Mac.'
if [[ -z "$app" ]]; then
    for candidate in "$HOME/Applications/Spotify.app" /Applications/Spotify.app; do
        if [[ -d "$candidate" && ! -L "$candidate" ]]; then
            app="$candidate"
            break
        fi
    done
    [[ -n "$app" ]] || fail 'Spotify was not found in ~/Applications or /Applications. Use --app for a custom location.'
fi
[[ "$app" == /*.app && ! -L "$app" ]] || fail 'Specify an absolute .app path, without symlinks.'
[[ -d "$app" ]] || fail "No existing app at $app. Install Spotify there first or use --app."
app_parent="$(cd -P -- "$(/usr/bin/dirname "$app")" && pwd -P)"
app="$app_parent/${app##*/}"
state="$app_parent/.${app##*/}.spatial-patch"
backup="$state/original"
receipt="$state/patched.sha256"
relative_binary=Contents/MacOS/Spotify
expected_hash=14bc7cabd3d0aa79b5320e8acc08f5a6def26dab3fa20b104a1f952e7452a562

app_hash() {
    local binary="$1/$relative_binary" digest
    [[ -d "$1" && ! -L "$1" && -f "$binary" && ! -L "$binary" ]] ||
        fail "Spotify executable missing or a symlink: $binary"
    digest="$(/usr/bin/shasum -a 256 < "$binary")"
    printf '%s\n' "${digest%% *}"
}

swap_bundles() {
    /usr/bin/ruby -rfiddle/import - "$1" "$2" <<'RUBY'
module Darwin
  extend Fiddle::Importer
  dlload Fiddle.dlopen(nil)
  extern 'int renamex_np(const char *, const char *, unsigned int)'
end

# RENAME_SWAP exchanges two paths atomically on supported filesystems.
rename_swap = 0x00000002
if Darwin.renamex_np(ARGV.fetch(0), ARGV.fetch(1), rename_swap) != 0
  abort SystemCallError.new('Could not exchange app and backup', Fiddle.last_error).message
end
RUBY
}


active_hash="$(app_hash "$app")"
patched_hash=
if [[ -f "$receipt" && ! -L "$receipt" ]]; then
    IFS= read -r patched_hash < "$receipt"
    [[ "$patched_hash" =~ ^[[:xdigit:]]{64}$ && "$patched_hash" != "$expected_hash" ]] ||
        fail "Invalid patch receipt: $receipt"
fi

status=unsupported
if [[ "$active_hash" == "$expected_hash" ]]; then
    status=original
elif [[ -n "$patched_hash" && "$active_hash" == "$patched_hash" &&
        -d "$backup" && "$(app_hash "$backup")" == "$expected_hash" ]]; then
    status=patched
fi

if [[ "$mode" == check ]]; then
    printf '%s: %s\n' "$app" "$status"
    [[ "$status" != unsupported ]]
    exit
fi

if [[ "$mode" == menu ]]; then
    printf 'Spotify: %s\nStatus: %s\nQuit Spotify before making changes.\n' "$app" "$status"
    case "$status" in
        original) printf 'Press [p] to patch, or Enter to cancel: ' ;;
        patched) printf 'Press [r] to restore the original, or Enter to cancel: ' ;;
        *) fail "Unsupported or externally modified Spotify executable: $active_hash" ;;
    esac
    read -r choice
    case "$status:$choice" in
        original:p|original:P) mode=patch ;;
        patched:r|patched:R) mode=rollback ;;
        *) exit 0 ;;
    esac
fi

if [[ -z "${SPOTIFY_SPATIAL_LOCK_HELD:-}" ]]; then
    [[ ! -L "$state" ]] || fail "Backup directory is a symlink: $state"
    if [[ ! -d "$state" ]] && ! /bin/mkdir -m 700 "$state"; then
        fail "Cannot create the backup next to $app. To patch without administrator access, move Spotify to ~/Applications using Finder and run the patcher again."
    fi
    exec /usr/bin/ruby -e '
      lock_path, script, *args = ARGV
      lock = File.open(lock_path, File::RDWR | File::CREAT | File::NOFOLLOW, 0600)
      abort "Another patch or rollback is running." unless lock.flock(File::LOCK_EX | File::LOCK_NB)
      lock.close_on_exec = false
      exec({"SPOTIFY_SPATIAL_LOCK_HELD" => "1"}, "/bin/bash", script, *args)
    ' "$state/lock" "$0" "--$mode" --app "$app"
fi

if /usr/bin/pgrep -u "$(/usr/bin/id -u)" -x Spotify >/dev/null 2>&1; then
    fail 'Spotify is running. Quit it completely and run the patcher again.'
else
    process_status=$?
    if [[ "$process_status" != 1 ]]; then
        printf '%s\n' 'Process status is unavailable. Ensure Spotify is closed before using this command.' >&2
    fi
fi

if [[ "$mode" == rollback ]]; then
    [[ "$status" == patched ]] || fail 'No matching patched install and original backup were found.'
    swap_bundles "$app" "$backup"
    printf 'Restored original Spotify at %s\n' "$app"
    exit 0
fi

[[ "$status" == original ]] || fail "Expected the supported original Spotify. Current status: $status ($active_hash)."

# After a successful rollback or an interrupted install, reuse the verified patched bundle.
if [[ -e "$backup" || -L "$backup" ]]; then
    [[ -n "$patched_hash" && "$(app_hash "$backup")" == "$patched_hash" ]] ||
        fail "Backup slot contains an unexpected bundle. Preserved at $backup"
    /usr/bin/codesign --verify --deep --strict "$backup"
    swap_bundles "$app" "$backup"
    printf 'Patched Spotify at %s\n' "$app"
    exit 0
fi

stage="$(/usr/bin/mktemp -d "$state/stage.XXXXXXXX")"
trap '/bin/rm -rf -- "$stage"' EXIT
staged_app="$stage/Spotify.app"
/usr/bin/ditto "$app" "$staged_app"
[[ "$(app_hash "$staged_app")" == "$expected_hash" ]] || fail 'Spotify changed while it was being copied.'

/usr/bin/perl - "$staged_app/$relative_binary" <<'PERL'
use strict;
use warnings;
no warnings 'portable'; # The input is explicitly a 64-bit ARM Mach-O.
use Fcntl qw(SEEK_SET);

my ($path) = @ARGV;
open my $binary, '+<:raw', $path or die "Cannot open the Spotify executable: $!\n";

# These addresses map to file offsets relative to the __TEXT base for the supported hash.
my $base = 0x100000000;
my $stub = 0x10278b000; # Zero-filled executable __TEXT padding after __eh_frame.
my $factory = 0x100ee7f50;
my $create_renderer = 0x100eea55c;

sub branch {
    my ($from, $to, $link) = @_;
    my $delta = $to - $from;
    die "Invalid arm64 branch\n" if $delta % 4 || $delta < -(1 << 27) || $delta >= (1 << 27);
    return ($link ? 0x94000000 : 0x14000000) | (($delta >> 2) & 0x03ffffff);
}

sub adr {
    my ($from, $to, $reg) = @_;
    my $delta = $to - $from;
    die "Invalid ADR displacement\n" if $delta < -(1 << 20) || $delta >= (1 << 20);
    return 0x10000000 | (($delta & 3) << 29) | (($delta & 0x1ffffc) << 3) | $reg;
}

sub adrp {
    my ($from, $to, $reg) = @_;
    my $pages = ($to >> 12) - ($from >> 12);
    die "Invalid ADRP displacement\n" if $pages < -(1 << 20) || $pages >= (1 << 20);
    return 0x90000000 | (($pages & 3) << 29) | (($pages & 0x1ffffc) << 3) | $reg;
}

# Preserve the retained renderer returned by newAVSampleBufferAudioRenderer.
# Resolve the setter through Foundation, set mono/stereo/multichannel (0x7),
# and return the same retained renderer to the original caller.
my $msgsend_got = 0x1028f9088;
my $message_selector = "setAllowedAudioSpatializationFormats:\0";
my @code = (
    0xa9be7bfd, # stp x29, x30, [sp, #-32]!
    0x910003fd, # mov x29, sp
    0xa90153f3, # stp x19, x20, [sp, #16]
    branch($stub + 12, 0x102201d00, 1), # original renderer factory call
    0xaa0003f3, # mov x19, x0
    0,          # cbz x19, end (filled below)
    0xaa1f03e0, # mov x0, xzr (default allocator)
    0,          # adr x1, selector string (filled below)
    0x5280c002, # mov w2, #0x600 (ASCII)
    branch($stub + 36, 0x1021fa90c, 1), # CFStringCreateWithCString
    0,          # cbz x0, end (filled below)
    0xaa0003f4, # mov x20, x0
    branch($stub + 48, 0x1021fadec, 1), # NSSelectorFromString
    0xf81f0fe0, # str x0, [sp, #-16]! (save selector across CFRelease)
    0xaa1403e0, # mov x0, x20
    branch($stub + 60, 0x1021fa8b8, 1), # CFRelease
    0xf84107e1, # ldr x1, [sp], #16
    0xaa1303e0, # mov x0, x19
    0x528000e2, # mov w2, #7 (AVAudioSpatializationFormatMonoStereoAndMultichannel)
    adrp($stub + 76, $msgsend_got, 16),
    0xf9400000 | ((($msgsend_got & 0xfff) >> 3) << 10) | (16 << 5) | 16,
    0xd63f0200, # blr x16 (objc_msgSend)
);
my $end = scalar @code;
push @code,
    0xaa1303e0, # end: mov x0, x19
    0xa94153f3, # ldp x19, x20, [sp, #16]
    0xa8c27bfd, # ldp x29, x30, [sp], #32
    0xd65f03c0; # ret

$code[5] = 0xb4000000 | (($end - 5) << 5) | 19;
$code[7] = adr($stub + 28, $stub + 4 * scalar(@code), 1);
$code[10] = 0xb4000000 | (($end - 10) << 5);
my $payload = pack('V*', @code) . $message_selector;

my @edits = (
    [$factory, pack('H*', '09dcc039'), pack('V', branch($factory, 0x100ee8700, 0))],
    [$create_renderer, pack('H*', 'e95d4c94'), pack('V', branch($create_renderer, $stub, 1))],
    [$stub, "\0" x length($payload), $payload],
);
for my $edit (@edits) {
    my ($address, $expected) = @$edit;
    seek $binary, $address - $base, SEEK_SET or die "Cannot seek: $!\n";
    my $bytes = read $binary, my $original, length($expected);
    die sprintf("Unexpected bytes at 0x%x\n", $address)
        unless defined($bytes) && $bytes == length($expected) && $original eq $expected;
}
for my $edit (@edits) {
    my ($address, undef, $replacement) = @$edit;
    seek $binary, $address - $base, SEEK_SET or die "Cannot seek: $!\n";
    print {$binary} $replacement or die "Cannot write: $!\n";
}
close $binary or die "Cannot close the executable: $!\n";
PERL

# Finder metadata is not part of the executable and can prevent signing.
for attribute in com.apple.FinderInfo com.apple.ResourceFork; do
    /usr/bin/xattr -rd "$attribute" "$staged_app" 2>/dev/null || true
done
printf '%s\n' 'Signing and verifying the copy…'
/usr/bin/codesign --force --deep --sign - "$staged_app"
/usr/bin/codesign --verify --deep --strict "$staged_app"
app_hash "$staged_app" > "$stage/patched.sha256"
/bin/mv -f "$stage/patched.sha256" "$receipt"
/bin/mv -n "$staged_app" "$backup"
[[ ! -e "$staged_app" ]] || fail "Backup slot appeared while patching: $backup"
[[ "$(app_hash "$app")" == "$expected_hash" ]] || fail 'Spotify changed while the patch was prepared.'
swap_bundles "$app" "$backup"
printf 'Patched Spotify at %s\n' "$app"
