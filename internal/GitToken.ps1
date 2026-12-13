# Git over HTTPS with a token from an environment variable, for CI scripts. The token is handed to git by
# an inline credential helper that reads the variable when git asks, so it never appears in a command
# line, a URL, a config file or git's output.

# The git -c arguments that make the token in Variable the HTTPS password, with x-access-token as the
# user name as GitHub expects for App installation and Actions tokens. The empty helper first drops
# every helper configured on the machine, so a stored credential cannot be used instead.
function Get-GitTokenArgument([string]$Variable) {
    if ($Variable -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "'$Variable' is not an environment variable name." }
    $helper = '!f() { test "$1" = get && printf ''username=x-access-token\npassword=%s\n'' "$' + $Variable + '"; }; f'
    @('-c', 'credential.helper=', '-c', "credential.helper=$helper")
}
