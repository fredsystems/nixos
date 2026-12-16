#!/usr/bin/env zsh
# shellcheck shell=bash
# shellcheck disable=SC1091
#
# Thin wrapper: shared functions live in dotfiles/shell/40-functions.sh so
# bash and zsh share one source of truth.

# The omz git plugin defines `alias gsw='git switch'`; drop it so the gsw
# function below is used (an alias would also break parsing its definition).
unalias gsw 2>/dev/null

source "${HOME}/.config/shell/40-functions.sh"

if command -v compdef >/dev/null 2>&1; then
    compdef _git gsw=git-switch
fi
