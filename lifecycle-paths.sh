# Shared by the build and removal scripts. All staging paths are on the same
# filesystem as their live paths. Unlike mv -n, this never nests inside a
# directory that appeared at the destination and never replaces an existing item.
rename_exclusively() {
    /usr/bin/ruby --disable-gems -rfiddle -e '
        rename = Fiddle::Function.new(Fiddle::Handle::DEFAULT["renamex_np"],
            [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT], Fiddle::TYPE_INT)
        if rename.call(ARGV[0], ARGV[1], 0x00000004) != 0 # RENAME_EXCL
            error = Fiddle.last_error
            abort "Error: Cannot move #{ARGV[0]} to #{ARGV[1]}: #{SystemCallError.new(error).message}"
        end
    ' -- "$1" "$2"
}

path_exists() {
    [[ -e $1 || -L $1 ]]
}

path_identity() {
    stat -f '%d:%i' -- "$1"
}

path_matches_identity() {
    [[ -n $2 && ! -L $1 && $(path_identity "$1" 2>/dev/null) == "$2" ]]
}

plist_string_matches() {
    # Compare bytes directly; command substitution strips trailing newlines.
    plutil -extract "$2" raw -expect string -n -o - "$1" 2>/dev/null |
        cmp -s - <(printf '%s' "$3")
}

dooray_bundle_is_ours() {
    local bundle=$1
    [[ -d $bundle && ! -L $bundle && ! -L $bundle/Contents && ! -L $bundle/Contents/Info.plist &&
        ! -L $bundle/Contents/MacOS && ! -L $bundle/Contents/MacOS/DoorayBoard ]] &&
        plist_string_matches "$bundle/Contents/Info.plist" CFBundleIdentifier "$2"
}
