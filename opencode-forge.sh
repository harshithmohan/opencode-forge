# opencode-forge: keep mise shims on PATH and export tool roots for
# login/interactive shells. /etc/profile resets PATH for root, wiping the
# image's shim PATH; re-add it here.
# Non-login shells (docker exec sh -c, agent subprocesses) don't read this;
# they inherit PATH/JAVA_HOME/DOTNET_ROOT from the server process instead.
_of_shims="${MISE_DATA_DIR:-/mise/data}/shims"
case ":${PATH}:" in
    *":${_of_shims}:"*) ;;
    *) PATH="${_of_shims}:${PATH}"; export PATH ;;
esac
unset _of_shims
if command -v mise >/dev/null 2>&1; then
    _of_java_home="$(mise where java 2>/dev/null || true)"
    if [ -n "$_of_java_home" ]; then
        export JAVA_HOME="$_of_java_home"
    fi
    _of_dotnet_root="$(mise where dotnet 2>/dev/null || true)"
    if [ -n "$_of_dotnet_root" ]; then
        export DOTNET_ROOT="$_of_dotnet_root"
    fi
    unset _of_java_home _of_dotnet_root
fi