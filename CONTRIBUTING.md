# Contributing

This repository is one machine's working setup, published as a worked
example. Issues and pull requests are read, but the code is maintained for
the hardware it runs on.

## Commit hooks and the privacy check

`tools/scrub` checks a tree, the index or a commit against an untracked
deny list (`site.example/deny-list` shows the format) and the public
identity. Hooks are not cloned, so in each clone, once:

    git config core.hooksPath hooks
    git config user.name  "<public name>"
    git config user.email "<public email>"

Never edit this repository through a web interface: a web commit runs no
hook.

## Windows checkouts

On Windows, git records new files without their executable bit, and
git skips a hook that is not executable. `.gitattributes` keeps every
file LF; after adding a script, run
`git update-index --chmod=+x <file>` (the pre-commit hook refuses a
staged `#!` script that lacks the bit, once the hooks themselves are
executable: check `git ls-files -s hooks` shows 100755).

## Tests

Every change to a script comes with checks in its fixture suite
(`opt/*/*_TESTS.sh`, `tools/*_TESTS.sh`), and a new check counts only
after it has failed on a copy of the code without the change. The
suite headers name these controls.
