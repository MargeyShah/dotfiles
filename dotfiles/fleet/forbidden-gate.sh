#!/usr/bin/env bash
# Art. 7 hygiene gate — forbidden-terms scan (spec: gha-ci skill,
# hygiene-gate section; constitution Art. 7).
#
# Usage:
#   forbidden-gate.sh                  # scan stdin
#   forbidden-gate.sh file [file...]   # scan files
#   forbidden-gate.sh --commits <range>  # scan commit messages + ADDED diff
#                                       #   lines over a git range (the
#                                       #   commits being pushed)
#
# Matching: case-insensitive, term boundaries are alphanumeric ONLY — '_' and
# other punctuation act as separators, so embedded forms (github_<account> key
# names, <account>_bot handles) are caught too. A term never fires inside a
# longer word ("docker" does NOT match "dockerize").
#
# Fail-closed: missing/empty list or missing perl => exit 2 (never a silent
# pass). Any term hit => exit 1. Clean => exit 0.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
list="${FORBIDDEN_TERMS_LIST:-$here/forbidden-terms}"

if [[ ! -f "$list" ]]; then
  echo "forbidden-gate: list missing ($list) — FAIL CLOSED" >&2
  exit 2
fi
if ! command -v perl >/dev/null 2>&1; then
  echo "forbidden-gate: perl required — FAIL CLOSED" >&2
  exit 2
fi

run_perl() { # $1 = mode (files|commits), remaining args = sources/range
  local mode="$1"; shift
  perl -e '
    my $mode = shift @ARGV;
    my $list = shift @ARGV;
    open(my $lf, "<", $list) or die "forbidden-gate: cannot read $list\n";
    my @terms;
    while (my $t = <$lf>) { $t =~ s/\s+$//; next if $t =~ /^\s*(?:$|#)/; push @terms, $t; }
    close $lf;
    die "forbidden-gate: empty term list — FAIL CLOSED\n" unless @terms;
    my $re = join "|", map { "(?<![A-Za-z0-9])" . quotemeta($_) . "(?![A-Za-z0-9])" } @terms;
    my $hits = 0;
    my @sources;
    if ($mode eq "commits") {
      my $range = shift @ARGV;
      die "forbidden-gate: --commits needs a range\n" unless $range;
      # commit messages, then added diff lines only (a "-" line is content
      # being REMOVED — flagging it would punish the scrub itself)
      my $git = sub {
        my @args = @_;
        open(my $p, "-|", @args) or die "forbidden-gate: cannot run @args\n";
        my $out = do { local $/; <$p> } // "";
        close $p;
        die "forbidden-gate: @args failed (exit " . ($? >> 8) . ")\n" if $?;
        return $out;
      };
      push @sources, ["commit messages", $git->("git", "log", "--format=%B", $range)];
      my $diff = $git->("git", "diff", "-U0", $range);
      my $added = join "", map { "$_\n" } grep { /^\+/ && !/^\+\+\+/ } split /\n/, $diff;
      push @sources, ["diff ($range, added lines)", $added];
    } else {
      @ARGV = ("-") unless @ARGV;
      for my $f (@ARGV) {
        my $content;
        if ($f eq "-") {
          local $/;
          $content = <STDIN>;
        } else {
          my $in;
          open($in, "<", $f) or die "forbidden-gate: cannot read $f\n";
          $content = do { local $/; <$in> };
          close $in;
        }
        push @sources, [$f, $content // ""];
      }
    }
    for my $src (@sources) {
      my ($name, $text) = @$src;
      my $line = 0;
      for my $l (split /\n/, $text) {
        $line++;
        next unless $l =~ /$re/i;
        my %seen;
        my @found = grep { !$seen{lc $_}++ } ($l =~ /$re/gi);
        print STDERR "$name" . ($mode eq "commits" ? "" : ":$line") . ": " . join(", ", @found) . "\n";
        $hits++;
      }
    }
    exit($hits ? 1 : 0);
  ' "$mode" "$list" "$@"
}

if [[ "${1:-}" == "--commits" ]]; then
  run_perl commits "${@:2}"
else
  run_perl files "$@"
fi