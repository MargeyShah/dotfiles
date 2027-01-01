from ansible.errors import AnsibleFilterError


def fleet_validate_model_sets(model_sets, provider_hosts, local_providers, profiles, default_profile, agents):
    # Materialize Ansible/Jinja lazy containers before membership and dict lookups.
    provider_hosts = dict(provider_hosts or {})
    local_providers = set(local_providers or [])
    profiles = dict(profiles or {})
    agents = set(agents or [])
    bad = []
    for model_set, source in model_sets:
        if not isinstance(model_set, dict):
            bad.append(f"{source} must be an object")
            continue
        for agent, model in model_set.items():
            if agent not in agents:
                bad.append(f"{source} has unknown agent: {agent}")
                continue
            if not isinstance(model, str) or model.count("/") != 1:
                bad.append(f"{source}:{agent} must be provider/model, got {model!r}")
                continue
            provider, model_id = model.split("/", 1)
            if not model_id:
                bad.append(f"{source}:{agent} has an empty model id")
                continue
            if provider not in provider_hosts:
                bad.append(f"{source}:{agent} uses unknown provider: {provider}")
                continue
            host = provider_hosts[provider]
            profile = profiles.get(host, default_profile) or default_profile
            models = profile.get("models") or {}
            ok = False
            for model_key, entry in models.items():
                if not isinstance(entry, dict):
                    entry = {}
                family = entry.get("family")
                if provider in local_providers:
                    if isinstance(family, str) and family:
                        if model_id == model_key or model_id in (entry.get("prune_allowlist") or []):
                            ok = True
                        if model_id == family or model_id.startswith(family + "-"):
                            ok = True
                else:
                    if model_id == model_key or model_id in (entry.get("prune_allowlist") or []):
                        ok = True
            if not ok:
                bad.append(f"{source}:{agent} = {model} not served by {host}")
    if bad:
        raise AnsibleFilterError("opencode model guard: " + "; ".join(bad))
    return True


class FilterModule:
    def filters(self):
        return {"fleet_validate_model_sets": fleet_validate_model_sets}
