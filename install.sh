#!/bin/sh
set -eu

umask 077

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
SKILLS_DIR="$ROOT/skills"
ADAPTERS_FILE="$ROOT/adapters/agents.tsv"
GENERATED_LOCK="$ROOT/ai-prompts.lock"
USER_HOME=${UAS_HOME:-${HOME:?HOME is not set}}
STATE_HOME=${UAS_STATE_HOME:-${XDG_STATE_HOME:-$USER_HOME/.local/state}/universal-agent-skills}
STATE_FILE="$STATE_HOME/installed.tsv"

MODE=auto
AGENTS=codex,claude,opencode
SCOPE=global
PROJECT_DIR=
DRY_RUN=0
FORCE=0
UNINSTALL=0
UPDATE=0
ALL_SKILLS=0
SKILL_FILTER=

usage() {
  cat <<'EOF'
Usage: ./install.sh [options]

Options:
  --agents LIST       Comma-separated: codex,claude,opencode,copilot,universal,all
  --skill NAME        Install or remove one skill; repeat for multiple skills
  --all-skills        Also install the review and workflow skills generated from
                      AI_prompts; without it only the core skills are installed
  --mode MODE         auto, link, or copy (default: auto)
  --scope SCOPE       global or project (default: global)
  --project-dir DIR   Project root for --scope project (default: current dir)
  --update            Fast-forward the source repository before installing
  --uninstall         Remove installations owned by this repository
  --dry-run           Print planned changes without writing
  --force             Back up unmanaged conflicts before installing
  --version           Print the version and exit
  -h, --help          Show this help

Environment:
  UAS_HOME            Override the home directory (useful for testing)
  UAS_STATE_HOME      Override the state directory

Exit status: 0 on success, 1 when an operation fails, 2 for invalid usage.
EOF
}

print_version() {
  version=$(sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' \
    "$ROOT/.claude-plugin/plugin.json" 2>/dev/null | head -n 1)
  printf 'universal-agent-skills %s\n' "${version:-unknown}"
}

staged=
rollback_dir=
target=
lock_dir=

# .uas-tmp and .uas-old hold only managed copies a reinstall can reproduce; .uas-backup holds user data and is never removed here.
cleanup_staging() {
  if [ -n "$rollback_dir" ]; then
    if [ -e "$rollback_dir/target" ] && [ ! -e "$target" ] && [ ! -L "$target" ]; then
      mv "$rollback_dir/target" "$target" 2>/dev/null || true
    fi
    rm -rf -- "$rollback_dir"
    rollback_dir=
  fi
  if [ -n "$staged" ]; then
    rm -rf -- "$staged"
    staged=
  fi
}

release_lock() {
  if [ -n "$lock_dir" ]; then
    rm -rf -- "$lock_dir"
    lock_dir=
  fi
}

trap 'cleanup_staging; release_lock; exit 130' INT
trap 'cleanup_staging; release_lock; exit 143' TERM
trap 'cleanup_staging; release_lock; exit 129' HUP
trap 'release_lock' 0

say() {
  printf '%s\n' "$*"
}

warn() {
  printf 'warning: %s\n' "$*" >&2
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

usage_error() {
  printf 'error: %s\n' "$*" >&2
  exit 2
}

print_banner() {
  [ -t 1 ] || return 0
  if [ -n "${NO_COLOR:-}" ]; then
    white=
    grey=
    reset=
  else
    white=$(printf '\033[97m')
    grey=$(printf '\033[90m')
    reset=$(printf '\033[0m')
  fi
  printf '%s\n' \
    "${white}███████╗██╗  ██╗██╗██╗     ██╗     ███████╗${reset}" \
    "${white}██╔════╝██║ ██╔╝██║██║     ██║     ██╔════╝${reset}" \
    "${white}███████╗█████╔╝ ██║██║     ██║     ███████╗${reset}" \
    "${white}╚════██║██╔═██╗ ██║██║     ██║     ╚════██║${reset}" \
    "${white}███████║██║  ██╗██║███████╗███████╗███████║${reset}" \
    "${grey}╚══════╝╚═╝  ╚═╝╚═╝╚══════╝╚══════╝╚══════╝${reset}"
}

valid_name() {
  printf '%s\n' "$1" | grep -Eq '^[a-z0-9]+(-[a-z0-9]+)*$'
}

append_skill_filter() {
  valid_name "$1" || usage_error "invalid skill name: $1"
  if [ -z "$SKILL_FILTER" ]; then
    SKILL_FILTER=$1
  else
    SKILL_FILTER="$SKILL_FILTER,$1"
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --agents)
      [ "$#" -ge 2 ] || usage_error "--agents requires a value"
      AGENTS=$2
      shift 2
      ;;
    --skill)
      [ "$#" -ge 2 ] || usage_error "--skill requires a value"
      append_skill_filter "$2"
      shift 2
      ;;
    --mode)
      [ "$#" -ge 2 ] || usage_error "--mode requires a value"
      MODE=$2
      shift 2
      ;;
    --scope)
      [ "$#" -ge 2 ] || usage_error "--scope requires a value"
      SCOPE=$2
      shift 2
      ;;
    --project-dir)
      [ "$#" -ge 2 ] || usage_error "--project-dir requires a value"
      PROJECT_DIR=$2
      shift 2
      ;;
    --update)
      UPDATE=1
      shift
      ;;
    --uninstall)
      UNINSTALL=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    --all-skills)
      ALL_SKILLS=1
      shift
      ;;
    --version)
      print_version
      exit 0
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage_error "unknown option: $1"
      ;;
  esac
done

case "$MODE" in
  auto | link | copy) ;;
  *) usage_error "--mode must be auto, link, or copy" ;;
esac

case "$SCOPE" in
  global | project) ;;
  *) usage_error "--scope must be global or project" ;;
esac

[ -d "$SKILLS_DIR" ] || die "missing canonical skills directory: $SKILLS_DIR"
[ -f "$ADAPTERS_FILE" ] || die "missing adapter registry: $ADAPTERS_FILE"

if [ "$SCOPE" = project ]; then
  PROJECT_DIR=${PROJECT_DIR:-$(pwd -P)}
  if [ ! -d "$PROJECT_DIR" ]; then
    usage_error "project directory does not exist: $PROJECT_DIR"
  fi
  BASE_DIR=$(CDPATH='' cd -- "$PROJECT_DIR" && pwd -P)
else
  BASE_DIR=$USER_HOME
fi

adapter_path() {
  agent=$1
  column=2
  [ "$SCOPE" = project ] && column=3
  awk -F '\t' -v agent="$agent" -v column="$column" '
    $0 !~ /^#/ && $1 == agent { if (NF != 3) exit 1; print $column; found = 1; exit }
    END { if (!found) exit 1 }
  ' "$ADAPTERS_FILE"
}

normalize_agents() {
  raw=$(printf '%s' "$AGENTS" | tr -d ' ' | tr '[:upper:]' '[:lower:]')
  [ -n "$raw" ] || usage_error "--agents cannot be empty"
  case ",$raw," in
    *,all,*) raw=codex,claude,opencode ;;
  esac

  result=
  old_ifs=$IFS
  IFS=,
  for agent in $raw; do
    case "$agent" in
      universal | copilot) agent=codex ;;
    esac
    valid_name "$agent" || usage_error "invalid agent id: $agent"
    adapter_path "$agent" >/dev/null || usage_error "unsupported agent: $agent"
    case ",$result," in
      *",$agent,"*) ;;
      *)
        if [ -z "$result" ]; then result=$agent; else result="$result,$agent"; fi
        ;;
    esac
  done
  IFS=$old_ifs
  printf '%s\n' "$result"
}

SELECTED_AGENTS=$(normalize_agents)

skill_selected() {
  [ -z "$SKILL_FILTER" ] && return 0
  case ",$SKILL_FILTER," in
    *",$1,"*) return 0 ;;
    *) return 1 ;;
  esac
}

generated_skill() {
  [ -f "$GENERATED_LOCK" ] &&
    awk -v name="$1" '$1 == "skill" && $2 == name { found = 1 } END { exit !found }' "$GENERATED_LOCK"
}

# Generated skills are task-shaped, so a plain install keeps them out of every session.
install_selected() {
  skill_selected "$1" || return 1
  [ -n "$SKILL_FILTER" ] || [ "$ALL_SKILLS" -eq 1 ] || ! generated_skill "$1"
}

agent_selected() {
  case ",$SELECTED_AGENTS," in
    *",$1,"*) return 0 ;;
    *) return 1 ;;
  esac
}

list_skills() {
  for skill_dir in "$SKILLS_DIR"/*/; do
    [ -f "$skill_dir/SKILL.md" ] || continue
    basename "$skill_dir"
  done | LC_ALL=C sort
}

validate_requested_skills() {
  [ -z "$SKILL_FILTER" ] && return 0
  old_ifs=$IFS
  IFS=,
  for name in $SKILL_FILTER; do
    [ -f "$SKILLS_DIR/$name/SKILL.md" ] || usage_error "unknown skill: $name"
  done
  IFS=$old_ifs
}

# Uninstall must keep working for skills that were removed from the repository.
[ "$UNINSTALL" -eq 1 ] || validate_requested_skills

print_banner

if [ "$UPDATE" -eq 1 ] && [ "$UNINSTALL" -eq 0 ]; then
  command -v git >/dev/null 2>&1 || die "git is required for --update"
  git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "source is not a git repository"
  dirty=$(git -C "$ROOT" status --porcelain) || die "cannot read the source repository status"
  if [ -n "$dirty" ]; then
    die "source repository has local changes; commit or stash them before --update"
  fi
  # bootstrap.sh checks out an exact ref, so its clones are detached and have nothing to fast-forward.
  if ! git -C "$ROOT" rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
    die "source checkout tracks no upstream branch; rerun bootstrap with the wanted --ref, or drop --update"
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    say "would run: git -C $ROOT pull --ff-only"
  else
    git -C "$ROOT" pull --ff-only
  fi
fi

if [ "$MODE" = auto ]; then
  MODE='link'
fi

state_record() {
  agent=$1
  skill=$2
  mode=$3
  source=$4
  target=$5
  [ "$DRY_RUN" -eq 1 ] && return 0

  mkdir -p "$STATE_HOME"
  temp=$(mktemp "$STATE_HOME/.installed.XXXXXX") || die "cannot create installer state staging file"
  if [ -f "$STATE_FILE" ]; then
    if ! awk -F '\t' -v target="$target" '$6 != target' "$STATE_FILE" >"$temp"; then
      rm -f -- "$temp"
      die "cannot update installer state"
    fi
  else
    : >"$temp"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$SCOPE" "$agent" "$skill" "$mode" "$source" "$target" >>"$temp"
  mv "$temp" "$STATE_FILE"
}

# Concurrent runs would lose state records and race on the same targets, so mutating runs take turns.
acquire_lock() {
  [ "$DRY_RUN" -eq 1 ] && return 0
  mkdir -p "$STATE_HOME"
  candidate="$STATE_HOME/.lock"
  waited=0
  until mkdir "$candidate" 2>/dev/null; do
    holder=$(cat "$candidate/pid" 2>/dev/null || true)
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
      rm -rf -- "$candidate"
      continue
    fi
    [ "$waited" -lt 60 ] || die "another install is running (remove $candidate if it is stale)"
    waited=$((waited + 1))
    sleep 1
  done
  lock_dir=$candidate
  printf '%s\n' "$$" >"$lock_dir/pid"
}

is_managed_copy() {
  target=$1
  source=$2
  marker="$target/.uas-managed"
  [ -f "$marker" ] || return 1
  [ "$(sed -n '1p' "$marker")" = 'managed-by=universal-agent-skills' ] &&
    [ "$(sed -n '2p' "$marker")" = "source=$source" ] &&
    [ "$(wc -l <"$marker" | tr -d ' ')" -eq 2 ]
}

is_owned_target() {
  target=$1
  source=$2
  if [ -L "$target" ]; then
    [ "$(readlink "$target")" = "$source" ]
  else
    is_managed_copy "$target" "$source"
  fi
}

remove_owned_target() {
  target=$1
  source=$2
  if [ ! -e "$target" ] && [ ! -L "$target" ]; then
    return 0
  fi
  is_owned_target "$target" "$source" || return 1
  if [ "$DRY_RUN" -eq 1 ]; then
    say "would remove: $target"
  else
    rm -rf -- "$target"
  fi
}

prepare_target() {
  target=$1
  source=$2
  if [ ! -e "$target" ] && [ ! -L "$target" ]; then
    return 0
  fi

  if is_owned_target "$target" "$source"; then
    if [ "$DRY_RUN" -eq 1 ]; then
      say "would replace managed target: $target"
    else
      rm -rf -- "$target"
    fi
    return 0
  fi

  [ "$FORCE" -eq 1 ] || die "refusing to overwrite unmanaged target: $target (use --force to back it up)"
  backup="$target.uas-backup-$(date -u +%Y%m%dT%H%M%SZ).$$"
  if [ "$DRY_RUN" -eq 1 ]; then
    say "would back up unmanaged target: $target -> $backup"
  else
    mv "$target" "$backup"
    say "backed up unmanaged target: $backup"
  fi
}

install_one() {
  agent=$1
  skill=$2
  source=$3
  target=$4

  if [ "$MODE" = link ] && [ -L "$target" ] && [ "$(readlink "$target")" = "$source" ]; then
    say "unchanged [$agent]: $skill"
    state_record "$agent" "$skill" link "$source" "$target"
    return 0
  fi

  parent=$(dirname -- "$target")
  if [ "$DRY_RUN" -eq 1 ]; then
    if [ -e "$target" ] || [ -L "$target" ]; then
      prepare_target "$target" "$source"
    fi
    say "would install [$agent/$MODE]: $skill -> $target"
    return 0
  fi

  mkdir -p "$parent"
  if [ "$MODE" = link ]; then
    if [ -e "$target" ] || [ -L "$target" ]; then
      prepare_target "$target" "$source"
    fi
    ln -sn -- "$source" "$target"
  else
    staged=$(mktemp -d "$parent/.$skill.uas-tmp.XXXXXX") || die "cannot create copy staging directory"
    if ! cp -R "$source/." "$staged/"; then
      rm -rf -- "$staged"
      die "cannot stage skill copy: $skill"
    fi
    if ! printf '%s\nsource=%s\n' 'managed-by=universal-agent-skills' "$source" >"$staged/.uas-managed"; then
      rm -rf -- "$staged"
      die "cannot write ownership marker: $skill"
    fi

    rollback_dir=
    backup=
    if [ -e "$target" ] || [ -L "$target" ]; then
      if is_owned_target "$target" "$source"; then
        rollback_dir=$(mktemp -d "$parent/.$skill.uas-old.XXXXXX") || {
          rm -rf -- "$staged"
          die "cannot create copy rollback directory"
        }
        if ! mv "$target" "$rollback_dir/target"; then
          rm -rf -- "$staged" "$rollback_dir"
          die "cannot stage existing managed target for replacement: $target"
        fi
      else
        if [ "$FORCE" -ne 1 ]; then
          rm -rf -- "$staged"
          die "refusing to overwrite unmanaged target: $target (use --force to back it up)"
        fi
        backup="$target.uas-backup-$(date -u +%Y%m%dT%H%M%SZ).$$"
        if ! mv "$target" "$backup"; then
          rm -rf -- "$staged"
          die "cannot back up unmanaged target: $target"
        fi
        say "backed up unmanaged target: $backup"
      fi
    fi

    if ! mv "$staged" "$target"; then
      if [ -n "$rollback_dir" ]; then
        if mv "$rollback_dir/target" "$target"; then
          rm -rf -- "$rollback_dir"
        else
          warn "failed to restore the previous managed target; recovery data remains in $rollback_dir"
        fi
      elif [ -n "$backup" ]; then
        if ! mv "$backup" "$target"; then
          warn "failed to restore the unmanaged target; recovery data remains in $backup"
        fi
      fi
      rm -rf -- "$staged"
      die "cannot activate staged skill copy: $skill"
    fi
    staged=
    if [ -n "$rollback_dir" ]; then
      rm -rf -- "$rollback_dir"
      rollback_dir=
    fi
  fi
  say "installed [$agent/$MODE]: $skill"
  state_record "$agent" "$skill" "$MODE" "$source" "$target"
}

uninstall_from_state() {
  [ -f "$STATE_FILE" ] || return 1
  temp=
  if [ "$DRY_RUN" -ne 1 ]; then
    temp=$(mktemp "$STATE_HOME/.installed.keep.XXXXXX") || die "cannot create installer state staging file"
  fi

  while IFS="$(printf '\t')" read -r record_scope agent skill mode source target || [ -n "$target" ]; do
    [ -n "$target" ] || continue
    if [ "$record_scope" != "$SCOPE" ] || ! agent_selected "$agent" || ! skill_selected "$skill"; then
      if [ "$DRY_RUN" -ne 1 ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$record_scope" "$agent" "$skill" "$mode" "$source" "$target" >>"$temp"
      fi
      continue
    fi

    relative=$(adapter_path "$agent") || die "state references unsupported agent: $agent"
    expected="$BASE_DIR/$relative/$skill"
    if [ "$target" != "$expected" ]; then
      # The state file covers every project, so a project-scope record outside this project belongs to another one.
      if [ "$SCOPE" != project ] || [ "${target#"$BASE_DIR"/}" != "$target" ]; then
        warn "state target is outside the expected adapter path; leaving it unchanged: $target"
      fi
      if [ "$DRY_RUN" -ne 1 ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$record_scope" "$agent" "$skill" "$mode" "$source" "$target" >>"$temp"
      fi
      continue
    fi

    if remove_owned_target "$target" "$source"; then
      if [ "$DRY_RUN" -eq 1 ]; then
        say "would unregister [$agent]: $skill"
      else
        say "removed [$agent]: $skill"
      fi
    else
      warn "target is no longer owned by this installer; leaving it unchanged: $target"
      if [ "$DRY_RUN" -ne 1 ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$record_scope" "$agent" "$skill" "$mode" "$source" "$target" >>"$temp"
      fi
    fi
  done <"$STATE_FILE"

  if [ "$DRY_RUN" -eq 1 ]; then
    :
  elif [ -s "$temp" ]; then
    mv "$temp" "$STATE_FILE"
  else
    rm -f -- "$temp" "$STATE_FILE"
  fi
  return 0
}

acquire_lock

if [ "$UNINSTALL" -eq 1 ]; then
  if uninstall_from_state; then
    exit 0
  fi
  warn "no installer state found; checking current canonical skills only"
  for agent in $(printf '%s' "$SELECTED_AGENTS" | tr ',' ' '); do
    relative=$(adapter_path "$agent")
    for skill in $(list_skills); do
      skill_selected "$skill" || continue
      source="$SKILLS_DIR/$skill"
      target="$BASE_DIR/$relative/$skill"
      if remove_owned_target "$target" "$source"; then
        if [ "$DRY_RUN" -eq 1 ]; then
          say "would unregister [$agent]: $skill"
        else
          say "removed [$agent]: $skill"
        fi
      fi
    done
  done
  exit 0
fi

# A cached version is marked .orphaned_at instead of deleted, after an uninstall and (in Claude Code) after an update replaced it, so the plugin is gone only if no directory beside a marked one lacks the marker.
plugin_cache_orphaned() {
  cache_dir=$1
  orphan_markers=$(find "$cache_dir" -name '.orphaned_at' 2>/dev/null || true)
  [ -n "$orphan_markers" ] || return 1
  while IFS= read -r orphan_marker; do
    marked_dir=$(dirname -- "$orphan_marker")
    [ "$marked_dir" = "$cache_dir" ] && continue
    for sibling_dir in "$(dirname -- "$marked_dir")"/*/; do
      [ -e "${sibling_dir}.orphaned_at" ] || return 1
    done
  done <<EOF
$orphan_markers
EOF
}

# Native plugin installs live beside the direct install and surface every skill a second time.
warn_native_plugin_duplicates() {
  [ "$SCOPE" = global ] || return 0
  for plugin_dir in \
    "$USER_HOME/.claude/plugins/cache/universal-agent-skills" \
    "$USER_HOME/.codex/plugins/cache/universal-agent-skills" \
    "$USER_HOME/.copilot/installed-plugins/universal-agent-skills"; do
    [ -d "$plugin_dir" ] || continue
    if plugin_cache_orphaned "$plugin_dir"; then
      continue
    fi
    warn "native plugin also installed: $plugin_dir"
    warn "the same skills will appear twice; remove one method (see README 'Uninstall')"
  done
}

for agent in $(printf '%s' "$SELECTED_AGENTS" | tr ',' ' '); do
  relative=$(adapter_path "$agent")
  case "$relative" in
    '' | /* | *..*) die "unsafe adapter path for $agent: $relative" ;;
  esac
  for skill in $(list_skills); do
    install_selected "$skill" || continue
    source="$SKILLS_DIR/$skill"
    target="$BASE_DIR/$relative/$skill"
    install_one "$agent" "$skill" "$source" "$target"
  done
done

warn_native_plugin_duplicates

say "done"
