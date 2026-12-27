# Sourced by the scripts that run xcodebuild, so they work with the Mac locked.
# On a locked Mac xcodebuild can't read Xcode's saved login and drops it from this list, signing the user out.
# So the list is empty while this runs. The login itself stays in the keychain; the list only holds its id.
list=DVTDeveloperAccountManagerAppleIDLists
saved="$HOME/Library/Application Support/tinymail-xcode-accounts.plist" # outlives a killed run; the next one puts it back
accounts() { defaults export com.apple.dt.Xcode - | plutil -extract $list xml1 -o - - 2>/dev/null; }
restore() {
    [ -f "$saved" ] || return 0
    # Left alone if someone signed in meanwhile.
    accounts | grep -q identifier || defaults write com.apple.dt.Xcode $list "$(sed -n '/<dict>/,/^<\/dict>/p' "$saved")"
    if accounts | grep -q identifier; then rm "$saved"; else echo "Xcode's account list is still in $saved" >&2; fi
}
restore
trap restore EXIT
trap 'exit 1' HUP INT TERM
if accounts | grep -q identifier; then
    accounts > "$saved"
    defaults write com.apple.dt.Xcode $list '<dict/>'
fi
