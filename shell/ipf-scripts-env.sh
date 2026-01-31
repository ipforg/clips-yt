# IPF scripts environment
# Adds ~/.local/bin to PATH exactly once (idempotent).

case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) export PATH="$HOME/.local/bin:$PATH" ;;
esac
