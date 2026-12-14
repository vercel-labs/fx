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

# clean_git ROOT ARGS... runs git with ARGS on the repository at ROOT, in a
# subshell with no GIT_* variable, no system or global config, no personal
# excludes or attributes file, and git's messages in English. It returns
# git's status.
clean_git() {
  local root=$1
  shift
  (
    while IFS= read -r name; do
      unset -- "$name"
    done < <(compgen -e | grep '^GIT_' || true)
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null LC_ALL=C
    exec git -C "$root" -c core.excludesFile=/dev/null -c core.attributesFile=/dev/null "$@"
  )
}
