LIB_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/lib"

# make_src_repo — build a throwaway source repo in $TMP/src with:
#   main:  file.txt = "base", other.txt = "keep"
#   feat:  file.txt gets a second line ("feat change")
# Prints the repo path. Callers pre-create $TMP.
make_src_repo() {
  local r="$TMP/src"
  git init -q "$r" &&
    git -C "$r" symbolic-ref HEAD refs/heads/main &&
    git -C "$r" config user.email test@test &&
    git -C "$r" config user.name test &&
    git -C "$r" config commit.gpgsign false &&
    printf 'base\n' > "$r/file.txt" &&
    printf 'keep\n' > "$r/other.txt" &&
    git -C "$r" add -A &&
    git -C "$r" commit -q -m base &&
    git -C "$r" checkout -q -b feat &&
    printf 'base\nfeat change\n' > "$r/file.txt" &&
    git -C "$r" commit -q -am feat &&
    git -C "$r" checkout -q main || return 1
  printf '%s\n' "$r"
}
