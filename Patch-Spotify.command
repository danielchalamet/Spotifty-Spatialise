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
relative_binary=Contents/MacOS/Spotify
legacy_hash=14bc7cabd3d0aa79b5320e8acc08f5a6def26dab3fa20b104a1f952e7452a562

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


patch_binary() {
/usr/bin/perl - "$1" "$2" <<'PERL'
use strict;
use warnings;
no warnings 'portable'; # The input is explicitly a 64-bit ARM Mach-O.
use Fcntl qw(SEEK_SET);

my ($mode, $path) = @ARGV;
open my $binary, ($mode eq 'inspect' ? '<:raw' : '+<:raw'), $path or die "Cannot open the Spotify executable: $!\n";

# Resolve this renderer layout by instruction and symbol evidence, never by file hash.
my $data = do { local $/; <$binary> };
sub need { die "Unsupported Spotify layout: $_[0]\n" unless $_[1]; }
sub bytes {
    my ($offset, $size) = @_;
    need('file range is invalid', $offset >= 0 && $size >= 0 && $offset + $size <= length($data));
    return substr($data, $offset, $size);
}
sub u32 { unpack 'V', bytes($_[0], 4) }
sub u64 { unpack 'Q<', bytes($_[0], 8) }
sub field_name { bytes($_[0], 16) =~ s/\0.*//sr }

need('expected an arm64 Mach-O executable', u32(0) == 0xfeedfacf &&
     u32(4) == 0x0100000c && u32(8) == 0 && u32(12) == 2);
my (%section, @text_sections, $text_segment, $symbols, $indirect);
my $end_commands = 32 + u32(20);
my $cursor = 32;
for (1 .. u32(16)) {
    my ($command, $size) = (u32($cursor), u32($cursor + 4));
    need('malformed load commands', $size >= 8 && $cursor + $size <= $end_commands);
    if ($command == 0x19) {
        need('malformed segment', $size >= 72 && u32($cursor + 64) <= ($size - 72) / 80);
        my $segment = field_name($cursor + 8);
        if ($segment eq '__TEXT') {
            $text_segment = [u64($cursor + 24), u64($cursor + 32),
                             u64($cursor + 40), u64($cursor + 48), u32($cursor + 60)];
        }
        for my $i (0 .. u32($cursor + 64) - 1) {
            my $record = $cursor + 72 + 80 * $i;
            my $entry = [u64($record + 32), u64($record + 40), u32($record + 48),
                         u32($record + 64), u32($record + 68), u32($record + 72)];
            $section{"$segment," . field_name($record)} = $entry;
            push @text_sections, $entry if $segment eq '__TEXT';
        }
    } elsif ($command == 2 && $size >= 24) {
        $symbols = [map { u32($cursor + $_) } (8, 12, 16, 20)];
    } elsif ($command == 0xb && $size >= 80) {
        $indirect = [u32($cursor + 56), u32($cursor + 60)];
    }
    $cursor += $size;
}
my $text = $section{'__TEXT,__text'};
my $objc_stubs = $section{'__TEXT,__objc_stubs'};
my $selrefs = $section{'__DATA,__objc_selrefs'};
my $methname = $section{'__TEXT,__objc_methname'};
my $stubs = $section{'__TEXT,__stubs'};
my $got = $section{'__DATA_CONST,__got'};
need('required Mach-O tables are missing', $text_segment && $symbols && $indirect &&
     $text && $objc_stubs && $selrefs && $methname && $stubs && $got);

sub offset_at {
    my ($part, $address, $size) = @_;
    return undef if $address < $part->[0] || $address + $size > $part->[0] + $part->[1];
    return $part->[2] + $address - $part->[0];
}
sub cstring_at {
    my ($offset, $limit) = @_;
    return undef if $offset >= $limit;
    my $end = index($data, "\0", $offset);
    return undef if $end < 0 || $end >= $limit;
    return bytes($offset, $end - $offset);
}
sub imported {
    my ($part, $stride, $name) = @_;
    my ($symoff, $count, $strings, $string_size) = @$symbols;
    my @found;
    for my $i (0 .. int($part->[1] / $stride) - 1) {
        my $index = $part->[4] + $i;
        need('indirect symbol table is invalid', $index < $indirect->[1]);
        my $symbol = u32($indirect->[0] + 4 * $index);
        next if $symbol >= $count;
        my $name_index = u32($symoff + 16 * $symbol);
        next if $name_index >= $string_size;
        my $spelling = cstring_at($strings + $name_index, $strings + $string_size);
        push @found, $part->[0] + $i * $stride if defined($spelling) && $spelling eq $name;
    }
    need("expected exactly one $name import", @found == 1);
    return $found[0];
}
need('unexpected import layout', ($stubs->[3] & 0xff) == 8 && $stubs->[5] == 12 &&
     ($got->[3] & 0xff) == 6);
my $cf_string = imported($stubs, 12, '_CFStringCreateWithCString');
my $ns_selector = imported($stubs, 12, '_NSSelectorFromString');
my $cf_release = imported($stubs, 12, '_CFRelease');
my $objc_release = imported($stubs, 12, '_objc_release');
my $msgsend_got = imported($got, 8, '_objc_msgSend');

sub sext { my ($value, $bits) = @_; return $value - (($value >> ($bits - 1)) << $bits); }
sub dest {
    my ($pc, $word, $conditional) = @_;
    return $pc + 4 * ($conditional ? sext(($word >> 5) & 0x7ffff, 19) : sext($word & 0x3ffffff, 26));
}
sub page_load {
    my ($pc, $adrp, $ldr, $reg) = @_;
    return undef unless ($adrp & 0x9f00001f) == (0x90000000 | $reg) &&
        ($ldr & 0xffc003ff) == (0xf9400000 | ($reg << 5) | $reg);
    my $pages = sext(((($adrp >> 5) & 0x7ffff) << 2) | (($adrp >> 29) & 3), 21);
    return ($pc & ~0xfff) + 4096 * $pages + 8 * (($ldr >> 10) & 0xfff);
}
sub selector_stub {
    my ($target, $name) = @_;
    my $offset = offset_at($objc_stubs, $target, 20);
    return 0 unless defined $offset;
    my @words = unpack 'V*', bytes($offset, 20);
    return 0 unless $words[4] == 0xd61f0200;
    my $slot = page_load($target, @words[0, 1], 1);
    my $send = page_load($target + 8, @words[2, 3], 16);
    return 0 unless defined($slot) && defined($send) && $send == $msgsend_got;
    my $ref = offset_at($selrefs, $slot, 8);
    return 0 unless defined $ref;
    # Current Spotify builds use a chained image-relative rebase for these slots.
    my $pointer = u64($ref);
    my $string = offset_at($methname, $pointer, 1);
    if (!defined($string) && !(($pointer >> 36) & 0x7fff) && !($pointer >> 63)) {
        $string = offset_at($methname, $text_segment->[0] + ($pointer & 0xfffffffff), 1);
    }
    return 0 unless defined $string;
    return (cstring_at($string, $methname->[2] + $methname->[1]) // '') eq $name;
}
sub candidates {
    my ($first, $validator) = @_;
    my $needle = pack('V', $first);
    my $offset = $text->[2] - 1;
    my @found;
    while (($offset = index($data, $needle, $offset + 1)) >= 0 && $offset < $text->[2] + $text->[1]) {
        next if ($offset - $text->[2]) % 4;
        my $address = $text->[0] + $offset - $text->[2];
        my $result = $validator->($address, $offset);
        push @found, $result if $result;
    }
    return @found;
}

# The packed comparison spells AVFoundation. Decode its taken branch and
# verify the constructor prelude before changing the backend selector.
my @factories = candidates(0x91008013, sub {
    my ($pc, $offset) = @_;
    return unless defined offset_at($text, $pc, 88);
    my @w = unpack 'V*', bytes($offset, 88);
    my @compare = (0xd28ac82a, 0xf2ade8ca, 0xf2cdceaa, 0xf2ec2c8a, 0xeb0a013f,
                   0x528d2e89, 0x72adcde9, 0x7a490100);
    return unless $w[1] == 0x39c0dc09 && $w[3] == 0xaa1303e8 && $w[4] == 0x7100313f &&
        $w[11] == 0xf9400109 && $w[12] == 0xb9400908 &&
        pack('V*', @w[13..20]) eq pack('V*', @compare) &&
        ($w[21] & 0xff00001f) == 0x54000000;
    my $target = dest($pc + 84, $w[21], 1);
    my $target_offset = offset_at($text, $target, 36);
    return unless defined($target_offset) && $target > $pc && $target - $pc < 0x2000;
    my @t = unpack 'V*', bytes($target_offset, 36);
    return unless ($t[0] & 0x9f00001f) == 0x90000008 && ($t[1] & 0xffc003ff) == 0xf9400100 &&
        ($t[2] & 0xfc000000) == 0x94000000 && ($t[6] & 0xfc000000) == 0x94000000 &&
        pack('V*', @t[3..5, 7..8]) eq pack('V*', 0xaa0003fb, 0x52800800, 0xf9001ffb, 0xaa0003f7, 0xf900081f);
    return [$pc + 4, $target];
});
need('expected exactly one AVFoundation backend branch', @factories == 1);
my ($factory, $av_target) = @{$factories[0]};

# Match renderer setup, then resolve both Objective-C selectors and release calls.
my @renderers = candidates(0xf9400e60, sub {
    my ($pc, $offset) = @_;
    return unless defined offset_at($text, $pc, 48);
    my @w = unpack 'V*', bytes($offset, 48);
    return unless pack('V*', @w[2..4, 6, 8..10]) eq pack('V*',
        0xf9401268, 0xf9001260, 0xaa0803e0, 0xf9400e60, 0xf9401668, 0xf9001660, 0xaa0803e0);
    return if grep { ($w[$_] & 0xfc000000) != 0x94000000 } (1, 5, 7, 11);
    my ($renderer, $release_a, $clock, $release_b) =
        map { dest($pc + $_ * 4, $w[$_], 0) } (1, 5, 7, 11);
    return unless $release_a == $objc_release && $release_b == $objc_release &&
        selector_stub($renderer, 'newAVSampleBufferAudioRenderer') &&
        selector_stub($clock, 'newAVSampleBufferRenderSynchronizer');
    return [$pc + 4, $renderer, $w[1]];
});
need('expected exactly one sample-buffer renderer initialization', @renderers == 1);
my ($create_renderer, $renderer_factory, $renderer_instruction) = @{$renderers[0]};

my ($base, $virtual_size, $file_start, $file_size, $protection) = @$text_segment;
need('unexpected executable segment mapping', $file_start == 0 && $file_size <= $virtual_size &&
     $protection == 5 && $text->[0] - $base == $text->[2]);
my $occupied = 0;
for my $part (@text_sections) {
    my $end = $part->[2] + $part->[1];
    $occupied = $end if $end > $occupied;
}
my $stub = $base + (($occupied + 15) & ~15);
need('insufficient verified executable padding', $file_size - ($stub - $base) >= 160 &&
     bytes($stub - $base, 160) eq "\0" x 160);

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
my $message_selector = "setAllowedAudioSpatializationFormats:\0";
my @code = (
    0xa9be7bfd, # stp x29, x30, [sp, #-32]!
    0x910003fd, # mov x29, sp
    0xa90153f3, # stp x19, x20, [sp, #16]
    branch($stub + 12, $renderer_factory, 1), # original renderer factory call
    0xaa0003f3, # mov x19, x0
    0,          # cbz x19, end (filled below)
    0xaa1f03e0, # mov x0, xzr (default allocator)
    0,          # adr x1, selector string (filled below)
    0x5280c002, # mov w2, #0x600 (ASCII)
    branch($stub + 36, $cf_string, 1), # CFStringCreateWithCString
    0,          # cbz x0, end (filled below)
    0xaa0003f4, # mov x20, x0
    branch($stub + 48, $ns_selector, 1), # NSSelectorFromString
    0xf81f0fe0, # str x0, [sp, #-16]! (save selector across CFRelease)
    0xaa1403e0, # mov x0, x20
    branch($stub + 60, $cf_release, 1), # CFRelease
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
    [$factory, pack('H*', '09dcc039'), pack('V', branch($factory, $av_target, 0))],
    [$create_renderer, pack('V', $renderer_instruction), pack('V', branch($create_renderer, $stub, 1))],
    [$stub, "\0" x length($payload), $payload],
);
for my $edit (@edits) {
    my ($address, $expected) = @$edit;
    seek $binary, $address - $base, SEEK_SET or die "Cannot seek: $!\n";
    my $bytes = read $binary, my $original, length($expected);
    die sprintf("Unexpected bytes at 0x%x\n", $address)
        unless defined($bytes) && $bytes == length($expected) && $original eq $expected;
}
exit 0 if $mode eq 'inspect';
for my $edit (@edits) {
    my ($address, undef, $replacement) = @$edit;
    seek $binary, $address - $base, SEEK_SET or die "Cannot seek: $!\n";
    print {$binary} $replacement or die "Cannot write: $!\n";
}
close $binary or die "Cannot close the executable: $!\n";
PERL

}

active_hash="$(app_hash "$app")"
original_hash="$active_hash"
record="$state/build-$original_hash"
status=unsupported

read_receipt() {
    local receipt_path="$1/patched.sha256"
    [[ -f "$receipt_path" && ! -L "$receipt_path" ]] || return 1
    IFS= read -r patched_hash < "$receipt_path" &&
        [[ "$patched_hash" =~ ^[0-9a-f]{64}$ ]]
}

# The old release stored one backup at the root. Keep its rollback working.
if [[ "$active_hash" == "$legacy_hash" && -d "$state/original" ]]; then
    record="$state"
fi
for candidate_record in "$state" "$state"/build-*; do
    [[ -d "$candidate_record" && ! -L "$candidate_record" ]] || continue
    if read_receipt "$candidate_record" && [[ "$active_hash" == "$patched_hash" ]]; then
        candidate_hash="${candidate_record##*/build-}"
        [[ "$candidate_record" != "$state" ]] || candidate_hash="$legacy_hash"
        if [[ "$candidate_hash" =~ ^[0-9a-f]{64}$ && -d "$candidate_record/original" &&
              "$(app_hash "$candidate_record/original")" == "$candidate_hash" ]]; then
            [[ "$status" != patched ]] || fail 'Multiple matching backups. All copies were preserved.'
            status=patched
            original_hash="$candidate_hash"
            record="$candidate_record"
        fi
    fi
done
if [[ "$status" != patched ]] && patch_binary inspect "$app/$relative_binary"; then
    status=original
fi
backup="$record/original"
receipt="$record/patched.sha256"
patched_hash=
read_receipt "$record" || true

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

[[ "$status" == original ]] || fail "No compatible unmodified Spotify audio path found ($active_hash)."
[[ ! -L "$record" ]] || fail "Backup record is a symlink: $record"
/bin/mkdir -m 700 "$record" 2>/dev/null || [[ -d "$record" ]] || fail "Cannot create backup record: $record"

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
[[ "$(app_hash "$staged_app")" == "$original_hash" ]] || fail 'Spotify changed while it was being copied.'

patch_binary apply "$staged_app/$relative_binary"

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
[[ "$(app_hash "$app")" == "$original_hash" ]] || fail 'Spotify changed while the patch was prepared.'
swap_bundles "$app" "$backup"
printf 'Patched Spotify at %s\n' "$app"
