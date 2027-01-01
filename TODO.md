# TODO

## Windows PowerShell `q` fleet SSH helper

Status: open

Add a PowerShell `q` helper for the Windows node and deploy/update it through the existing Windows provisioning path (Ansible and/or WSL-driven fresh-install convergence). Derive destinations from the Windows SSH config rather than adding a parallel fleet roster. Match the useful behavior of the existing zsh `q()`: list/select other fleet hosts, exclude the current host, wake the selection through the fleet wake app when needed, then SSH using the existing aliases/config semantics. Add fresh-install and idempotency verification.

Optional: include a Windows Terminal Zellij config only if Ctrl-key support is confirmed straightforward; otherwise keep Zellij out of scope.
