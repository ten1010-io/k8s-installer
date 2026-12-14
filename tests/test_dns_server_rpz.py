"""The extra zone of the dns server of the ki cp nodes, served whole (zone) or
as a response policy zone (rpz) that answers the names it lists and passes the
rest of the zone on to the upstream servers.

At LGD (12-05) the extra zone was the company's own domain. Served whole, every
name of it the cluster asked for - the mail server, the sms gateway, the hosts
of other teams - came back as the ingress or as not existing, from inside the
cluster only. It was put right by hand as a response policy zone on 12-06."""
from jinja2 import Environment, FileSystemLoader, StrictUndefined, Undefined

from conftest import REPO, assert_accepted, assert_refused

TEMPLATES = REPO / "scripts" / "ki-cp-node" / "dns-server" / "templates"


def render(template, *, strict=False, **variables):
    environment = Environment(loader=FileSystemLoader(str(TEMPLATES)), keep_trailing_newline=True,
                              undefined=StrictUndefined if strict else Undefined)
    return environment.get_template(template).render(**variables)


def named_conf_local(**variables):
    return render("named.conf.local.j2", internal_network_zone="ki.local", **variables)


def named_conf_options(response_policy_zone):
    return render("named.conf.options.j2", strict=True, upstream_servers=["10.0.0.53"],
                  recursion="yes", dnssec_validation="auto", response_policy_zone=response_policy_zone)


RECORDS = [{"name": "aip", "ip": "10.0.0.20"}, {"name": "*.aip", "ip": "10.0.0.20"},
           {"name": "@", "ip": "10.0.0.21"}]


def test_a_site_that_does_not_name_the_mode_gets_the_files_it_always_had():
    """zone is the fallback, and a cluster that never names the mode renders
    named.conf.local and named.conf.options as before, so taking the release
    reloads nothing."""
    unnamed = named_conf_local(internal_network_extra_zone="example.com")
    zone = named_conf_local(internal_network_extra_zone="example.com", internal_network_extra_zone_mode="zone")

    assert unnamed == zone
    assert 'zone "example.com" {' in zone
    assert "rpz" not in zone
    assert "response-policy" not in named_conf_options("")


def test_no_extra_zone_renders_no_zone_in_either_mode():
    assert named_conf_local(internal_network_extra_zone=None) == \
        named_conf_local(internal_network_extra_zone=None, internal_network_extra_zone_mode="rpz")
    assert "extra" not in named_conf_local(internal_network_extra_zone=None)


def test_rpz_declares_a_policy_zone_rather_than_the_zone_itself():
    local = named_conf_local(internal_network_extra_zone="example.com", internal_network_extra_zone_mode="rpz")
    options = named_conf_options("rpz.example.com")

    assert 'zone "example.com" {' not in local
    assert 'zone "rpz.example.com" {' in local
    assert "allow-query { none; };" in local
    assert 'response-policy { zone "rpz.example.com"; } break-dnssec yes qname-wait-recurse no;' in options
    # Inside the options block, which is the last thing of the file
    assert options.rstrip().endswith("};")
    assert options.index("response-policy") > options.index("allow-recursion")


def test_the_policy_records_are_the_names_asked_for_under_the_origin_of_the_zone():
    db = render("internal-network-extra-zone-rpz-db.j2", strict=True,
                internal_network_extra_zone="example.com", a_records=RECORDS)

    records = [line for line in db.splitlines() if " IN A " in line]
    assert records == ["aip.example.com IN A 10.0.0.20",
                       "*.aip.example.com IN A 10.0.0.20",
                       "example.com IN A 10.0.0.21"]
    # Relative owners: the origin of the policy zone is appended by named
    assert not any(line.split()[0].endswith(".") for line in records)


def rpz_site(hostvars, **overrides):
    localhost = hostvars["localhost"]
    localhost["internal_network_extra_zone"] = "example.com"
    localhost["internal_network_extra_zone_a_records"] = RECORDS
    localhost["internal_network_extra_zone_mode"] = "rpz"
    localhost["ki_cp_dns_server_upstream_servers"] = ["10.0.0.53"]
    localhost.update(overrides)


def test_rpz_with_names_of_aipub_and_upstream_servers_is_accepted(hostvars):
    rpz_site(hostvars)

    assert_accepted(hostvars)


def test_a_mode_that_is_neither_is_refused(hostvars):
    rpz_site(hostvars, internal_network_extra_zone_mode="policy")

    assert_refused(hostvars, naming="internal_network_extra_zone_mode")


def test_rpz_without_upstream_servers_is_refused(hostvars):
    rpz_site(hostvars, ki_cp_dns_server_upstream_servers=[])

    report = assert_refused(hostvars, naming="internal_network_extra_zone_mode")
    assert "ki_cp_dns_server_upstream_servers" in report


def test_rpz_without_an_extra_zone_is_refused(hostvars):
    rpz_site(hostvars, internal_network_extra_zone=None, internal_network_extra_zone_a_records=None)

    assert_refused(hostvars, naming="internal_network_extra_zone_mode")


def test_rpz_with_a_record_for_every_name_is_refused(hostvars):
    rpz_site(hostvars, internal_network_extra_zone_a_records=RECORDS + [{"name": "*", "ip": "10.0.0.20"}])

    assert_refused(hostvars, naming="internal_network_extra_zone_a_records")


def test_zone_keeps_accepting_a_record_for_every_name(hostvars):
    rpz_site(hostvars, internal_network_extra_zone_mode="zone",
             internal_network_extra_zone_a_records=[{"name": "*", "ip": "10.0.0.20"}])

    assert_accepted(hostvars)


def test_rpz_with_a_name_ending_in_a_dot_is_refused(hostvars):
    rpz_site(hostvars, internal_network_extra_zone_a_records=RECORDS + [{"name": "aip.example.com.", "ip": "10.0.0.20"}])

    assert_refused(hostvars, naming="internal_network_extra_zone_a_records")
