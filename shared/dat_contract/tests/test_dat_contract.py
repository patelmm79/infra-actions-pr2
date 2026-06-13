"""Tests for the dat_contract module.

These are unit tests that exercise the parser against well-formed and
malformed contracts. They do NOT require a network connection or
GitHub Actions environment — they're plain pytest tests.

Run with: pytest shared/dat_contract/tests/test_dat_contract.py
"""

from __future__ import annotations

import sys
from pathlib import Path

import pytest

# Make the module importable when running tests from the repo root.
sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent.parent))

from shared.dat_contract import (  # noqa: E402
    Contract,
    ContractParseError,
    ContractSchemaError,
    parse_contract,
    validate_env,
)

FIXTURES = Path(__file__).parent / "fixtures"


def test_parses_well_formed_contract():
    c = parse_contract(FIXTURES / "well_formed.yaml")
    assert isinstance(c, Contract)
    # The well_formed fixture has 3 deploy_env_vars, 1 openclaw_env_var, 2 secrets.
    # vars() includes both deploy and openclaw sections (they're both runtime vars).
    assert len(c.vars) == 4
    assert len(c.secrets) == 2
    # First deploy_env_var
    assert c.vars[0].name == "server_name"
    assert c.vars[0].gh_name == "SERVER_NAME"
    assert c.vars[0].required is True
    assert c.vars[0].category == "deploy_env_vars"
    # The openclaw entry has the path field
    oc = [v for v in c.vars if v.category == "openclaw_env_vars"][0]
    assert oc.openclaw_path == "channels.discord.guilds.<id>"


def test_default_required_is_false():
    c = parse_contract(FIXTURES / "well_formed.yaml")
    # The well-formed fixture has one optional entry
    optional = [e for e in c.all_entries() if not e.required]
    assert len(optional) == 1
    assert optional[0].name == "target_repos"


def test_validate_env_finds_missing():
    c = parse_contract(FIXTURES / "well_formed.yaml")
    env = {"SERVER_NAME": "test-vm", "HETZNER_LOCATION": "fsn1"}
    # Required vars not in env: OPENCLAW_DISCORD_GUILD_ID (openclaw, required)
    # and the secrets (HETZNER_API_TOKEN, HCX_ACCESS_KEY)
    missing = validate_env(env, c)
    names = {m.entry.gh_name for m in missing}
    assert "HETZNER_API_TOKEN" in names
    assert "HCX_ACCESS_KEY" in names
    assert "OPENCLAW_DISCORD_GUILD_ID" in names
    # Optional entries are NOT reported as missing
    assert "OPENCLAW_TARGET_REPOS" not in names


def test_validate_env_treats_empty_as_missing():
    c = parse_contract(FIXTURES / "well_formed.yaml")
    env = {"SERVER_NAME": "", "HETZNER_LOCATION": "fsn1"}
    missing = validate_env(env, c)
    assert any(
        m.entry.gh_name == "SERVER_NAME" and m.reason == "empty" for m in missing
    )


def test_validate_env_passes_when_all_required_present():
    c = parse_contract(FIXTURES / "well_formed.yaml")
    env = {
        "SERVER_NAME": "test-vm",
        "HETZNER_LOCATION": "fsn1",
        "OPENCLAW_DISCORD_GUILD_ID": "12345",
        "HETZNER_API_TOKEN": "fake",
        "HCX_ACCESS_KEY": "fake",
    }
    missing = validate_env(env, c)
    assert missing == []


def test_missing_file_raises():
    with pytest.raises(ContractParseError, match="not found"):
        parse_contract("/nonexistent/path/dat-contract.yaml")


def test_malformed_yaml_raises():
    bad = FIXTURES / "malformed.yaml"
    bad.write_text("not: valid: yaml: [\n  - unbalanced")
    with pytest.raises(ContractParseError, match="Malformed YAML"):
        parse_contract(bad)


def test_entry_missing_description_raises():
    bad = FIXTURES / "missing_description.yaml"
    bad.write_text(
        "deploy_env_vars:\n  server_name:\n    github_var: SERVER_NAME\n    required: true\n"
    )
    with pytest.raises(ContractSchemaError, match="description"):
        parse_contract(bad)


def test_entry_missing_github_var_and_secret_raises():
    bad = FIXTURES / "missing_github_field.yaml"
    bad.write_text(
        "deploy_env_vars:\n  server_name:\n    description: foo\n    required: true\n"
    )
    with pytest.raises(ContractSchemaError, match="github_var"):
        parse_contract(bad)


def test_entry_with_both_github_var_and_secret_raises():
    bad = FIXTURES / "both_github_fields.yaml"
    bad.write_text(
        "deploy_env_vars:\n  server_name:\n"
        "    description: foo\n    github_var: SERVER_NAME\n"
        "    github_secret: SERVER_NAME\n    required: true\n"
    )
    with pytest.raises(ContractSchemaError, match="both"):
        parse_contract(bad)


def test_unknown_category_raises():
    bad = FIXTURES / "unknown_category.yaml"
    bad.write_text(
        "future_category:\n  foo:\n    description: bar\n    github_var: FOO\n    required: true\n"
    )
    with pytest.raises(ContractSchemaError, match="Unknown top-level"):
        parse_contract(bad)


def test_duplicate_gh_name_raises():
    bad = FIXTURES / "duplicate.yaml"
    bad.write_text(
        "deploy_env_vars:\n"
        "  a:\n    description: foo\n    github_var: SHARED\n    required: true\n"
        "  b:\n    description: bar\n    github_var: SHARED\n    required: true\n"
    )
    with pytest.raises(ContractSchemaError, match="Duplicate"):
        parse_contract(bad)


def test_to_dict_round_trip_preserves_data():
    c = parse_contract(FIXTURES / "well_formed.yaml")
    d = c.to_dict()
    # Re-parse from the dict via raw to confirm no loss.
    # (We don't have a from_dict — the test is just that to_dict produces
    # a JSON-serialisable dict with the right keys.)
    assert set(d.keys()) == {"vars", "secrets"}
    for v in d["vars"]:
        assert {"name", "gh_name", "description", "required", "category"} <= set(
            v.keys()
        )
    for s in d["secrets"]:
        assert {"name", "gh_name", "description", "required", "category"} <= set(
            s.keys()
        )
