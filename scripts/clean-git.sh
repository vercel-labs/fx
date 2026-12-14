# shellcheck shell=bash
# git run on one repository, whatever the shell around it set: the shell
# twin of scripts/clean_git.py. A script sources this file from beside
# itself and runs `clean_git ROOT ARGS...` for each git command.
#
# A developer's shell or a git hook can set variables that change what git
# reads: GIT_DIR, GIT_WORK_TREE or GIT_INDEX_FILE point it at another
# repository, and GIT_LITERAL_PATHSPECS makes it read `:(exclude)...` as part
# of a file name. System, global, and personal config and ignore files can
# change what it lists too.
#
# Each variable is dropped with `export -n` in a subshell, which also drops
# one the shell marked readonly, and starts no other process.

# clean_git ROOT ARGS... runs git with ARGS on the repository at ROOT with no
# GIT_* variable, no system or global config, no personal excludes or
# attributes file, and git's messages in English. It returns git's status,
# or 1 without running git when the shell will not let it set those (a
# readonly GIT_CONFIG_GLOBAL, for one).
clean_git() {
  local root=$1 name
  shift
  (
    # Every variable whose name starts with GIT_, listed by bash itself.
    for name in "${!GIT_@}"; do
      export -n "${name?}"
    done
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null LC_ALL=C || exit 1
    exec git -C "$root" -c core.excludesFile=/dev/null -c core.attributesFile=/dev/null "$@"
  )
}

# fetch_git ROOT ARGS... runs a git command that reaches a remote, such as
# fetch, on the repository at ROOT. It keeps the shell's environment and
# config, since a fetch can need their credentials (GIT_ASKPASS,
# GIT_SSH_COMMAND, or a credential helper in the global config), and drops
# only the variables that point git at another repository, git's own list
# (`git rev-parse --local-env-vars`), and the two that change where it looks
# for one, so it fetches into the repository that clean_git reads. It returns
# 1 without running the command when it cannot read git's list.
fetch_git() {
  local root=$1 name names
  shift
  # A clean git gives the list, so GIT_TRACE cannot write into it; and the
  # list is a plain value, since bash ignores a failed process substitution.
  if ! names="$(clean_git "$root" rev-parse --local-env-vars)" || [ -z "$names" ]; then
    printf 'error: fetch_git cannot read the variables that point git at a repository\n' >&2
    return 1
  fi
  (
    while IFS= read -r name; do
      export -n "${name?}" || exit 1
    done <<<"$names"
    export -n GIT_CEILING_DIRECTORIES GIT_DISCOVERY_ACROSS_FILESYSTEM || exit 1
    exec git -C "$root" "$@"
  )
}
