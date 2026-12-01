package endpoint

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/simtabi/dbpantry/src/internal/config"
	"github.com/simtabi/dbpantry/src/internal/engine"
	"github.com/simtabi/dbpantry/src/internal/fixture"
)

func manifest(t *testing.T) engine.Manifest {
	t.Helper()
	es, err := engine.Load(filepath.Join("..", "..", "..", "engines"))
	if err != nil {
		t.Fatal(err)
	}
	return engine.NewManifest(es)
}

func settings(t *testing.T, env string, environ ...string) *config.Settings {
	t.Helper()
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, ".env"), []byte(env), 0o600); err != nil {
		t.Fatal(err)
	}
	s, err := config.Load(root, func() []string { return environ })
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func find(t *testing.T, d Document, name string) Endpoint {
	t.Helper()
	for _, e := range d.Endpoints {
		if e.Engine == name {
			return e
		}
	}
	t.Fatalf("no endpoint for %s", name)
	return Endpoint{}
}

func TestNonePublishesNothing(t *testing.T) {
	d, err := Resolve(manifest(t), settings(t, "MDB_PROFILES=\"pg,ui\"\n"), Options{})
	if err != nil {
		t.Fatal(err)
	}
	pg := find(t, d, "pg")
	if d.Publish != "none" || pg.Direct.Published != nil || pg.Pooled.Published != nil {
		t.Errorf("none mode published something: %+v", pg)
	}
	if !pg.Enabled || pg.Pooled.Enabled || find(t, d, "mysql").Enabled {
		t.Error("enabled flags do not follow the profiles")
	}
	for _, e := range d.Endpoints {
		if e.Engine == "ferretdb" {
			t.Error("an engine with no image has no endpoint")
		}
	}
}

// The arithmetic of scripts/gen-compose: base + offset, pooler + 100, an
// explicit HOST_PORT from the environment over the file.
func TestDirectPortsFollowGenCompose(t *testing.T) {
	s := settings(t, "MDB_PUBLISH=direct\nMDB_PORT_BASE=50000\nMDB_MYSQL_HOST_PORT=3399\n",
		"MDB_MYSQL_HOST_PORT=3400", "MDB_BIND_ADDR=0.0.0.0", "MDB_PUBLISH=none")
	d, err := Resolve(manifest(t), s, Options{Profiles: "pg,mysql,pooler"})
	if err != nil {
		t.Fatal(err)
	}
	pg, my := find(t, d, "pg"), find(t, d, "mysql")
	if d.Publish != "direct" {
		t.Fatal("MDB_PUBLISH comes from the env file only, as gen-compose reads it")
	}
	if p := pg.Direct.Published; p == nil || p.Port != 50000 || p.Address != "0.0.0.0" || p.Via != "direct" {
		t.Errorf("pg direct %+v", p)
	}
	if p := pg.Pooled.Published; p == nil || p.Port != 50100 {
		t.Errorf("pg pooled %+v", p)
	}
	if p := my.Direct.Published; p == nil || p.Port != 3400 {
		t.Errorf("mysql explicit host port %+v", p)
	}
	if !pg.Pooled.Enabled || !my.Pooled.Enabled || pg.Pooled.Superuser {
		t.Error("pooler flags wrong")
	}
	if c := find(t, d, "cassandra"); c.Direct.Published.Port != 50004 || c.BootBudget != engine.HeavyBootBudgetSeconds {
		t.Errorf("cassandra %+v", c)
	}
}

func TestProxyRoutesEnginesOnly(t *testing.T) {
	d, err := Resolve(manifest(t), settings(t, "MDB_PUBLISH=proxy\n"), Options{})
	if err != nil {
		t.Fatal(err)
	}
	pg := find(t, d, "pg")
	if p := pg.Direct.Published; p == nil || p.Port != 54000 || p.Via != "proxy" {
		t.Errorf("pg %+v", p)
	}
	if pg.Pooled.Published != nil {
		t.Error("the proxy does not route poolers")
	}
}

func TestBadPortsAreErrors(t *testing.T) {
	if _, err := Resolve(manifest(t), settings(t, "MDB_PORT_BASE=lots\n"), Options{}); err == nil {
		t.Error("a non-numeric base must fail")
	}
	if _, err := Resolve(manifest(t), settings(t, "MDB_PUBLISH=direct\nMDB_PG_HOST_PORT=99999\n"), Options{}); err == nil {
		t.Error("an out-of-range port must fail")
	}
}

func TestProfilesExpandPoolerLikeScriptsProfiles(t *testing.T) {
	m := manifest(t)
	got := Profiles(m, settings(t, ""), "pg,mysql,pooler")
	want := []string{"pg", "mysql", "mysql-pooler", "pg-pooler"}
	if len(got) != len(want) {
		t.Fatalf("%v", got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("got %v, want %v", got, want)
		}
	}
	if p := Profiles(m, settings(t, "", "PROFILES=mysql"), ""); len(p) != 1 || p[0] != "mysql" {
		t.Errorf("PROFILES: %v", p)
	}
	if p := Profiles(m, settings(t, ""), ""); len(p) != 2 || p[0] != "pg" || p[1] != "ui" {
		t.Errorf("default: %v", p)
	}
}

func TestProjectPrincipals(t *testing.T) {
	d, err := Resolve(manifest(t), settings(t, ""), Options{Project: "shop"})
	if err != nil {
		t.Fatal(err)
	}
	if ps := find(t, d, "mysql").Principals; len(ps) != 3 || ps[2].PasswordFile != "/run/secrets/mysql_shop_user_readonly_password.txt" {
		t.Errorf("%+v", ps)
	}
}

// The creator role (design.md D-124) is opt-in, so it is reported only when
// new-project --creator wrote its password file under the home's secrets/ (or
// secrets/fixture/ for the fixture), and on no engine whose file is absent.
func TestCreatorPrincipalOnlyWhenProvisioned(t *testing.T) {
	home := t.TempDir()
	creator := func(d Document, eng string) *engine.Principal {
		for _, p := range find(t, d, eng).Principals {
			if p.Role == "creator" {
				return &p
			}
		}
		return nil
	}

	d, err := Resolve(manifest(t), settings(t, ""), Options{Project: "shop", Home: home})
	if err != nil {
		t.Fatal(err)
	}
	if c := creator(d, "pg"); c != nil {
		t.Fatalf("a creator was reported with no password file: %+v", c)
	}

	write := func(rel string) {
		t.Helper()
		path := filepath.Join(home, "secrets", rel)
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte("x\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write("pg_shop_user_creator_password.txt")
	if d, err = Resolve(manifest(t), settings(t, ""), Options{Project: "shop", Home: home}); err != nil {
		t.Fatal(err)
	}
	want := engine.Principal{Role: "creator", User: "shop_user_creator", PasswordFile: "/run/secrets/pg_shop_user_creator_password.txt"} // #nosec G101 -- a file path, not a credential
	if c := creator(d, "pg"); c == nil || *c != want {
		t.Fatalf("pg creator = %+v, want %+v", c, want)
	}
	if c := creator(d, "mysql"); c != nil {
		t.Fatalf("mysql has no creator file but reported %+v", c)
	}

	// The fixture reads secrets/fixture/ only: the stack's file does not count.
	if d, err = Resolve(manifest(t), settings(t, "MDB_PUBLISH=direct\n"), Options{Project: "shop", Home: home, FixtureBase: 55000}); err != nil {
		t.Fatal(err)
	}
	if c := creator(d, "pg"); c != nil {
		t.Fatalf("the fixture reported the stack's creator: %+v", c)
	}
	write("fixture/pg_shop_user_creator_password.txt")
	if d, err = Resolve(manifest(t), settings(t, "MDB_PUBLISH=direct\n"), Options{Project: "shop", Home: home, FixtureBase: 55000}); err != nil {
		t.Fatal(err)
	}
	if c := creator(d, "pg"); c == nil || c.PasswordFile != "/run/secrets/fixture/pg_shop_user_creator_password.txt" {
		t.Fatalf("fixture creator = %+v", c)
	}
}

// --fixture reports the fixture's ports (base + offset, whatever the env file
// pins for the stack) and its projects' password files under secrets/fixture.
func TestFixtureEndpoints(t *testing.T) {
	d, err := Resolve(manifest(t), settings(t, "MDB_PUBLISH=direct\nMDB_PG_HOST_PORT=5442\n"), Options{Project: "t1", FixtureBase: 55000})
	if err != nil {
		t.Fatal(err)
	}
	if !d.Fixture || d.PortBase != 55000 {
		t.Fatalf("fixture=%v base=%d", d.Fixture, d.PortBase)
	}
	pg := find(t, d, "pg")
	e, _ := manifest(t).Engine("pg")
	if pg.Direct.Published == nil || pg.Direct.Published.Port != 55000+e.PortOffset {
		t.Fatalf("pg published %+v", pg.Direct.Published)
	}
	ps := pg.Principals
	if len(ps) < 2 || ps[len(ps)-2].PasswordFile != "/run/secrets/fixture/pg_t1_user_password.txt" {
		t.Fatalf("principals %+v", ps)
	}
	stack, err := Resolve(manifest(t), settings(t, "MDB_PUBLISH=direct\nMDB_PG_HOST_PORT=5442\n"), Options{Project: "t1"})
	if err != nil {
		t.Fatal(err)
	}
	if stack.Fixture || find(t, stack, "pg").Direct.Published.Port != 5442 {
		t.Fatalf("the stack's pinned port changed: %+v", find(t, stack, "pg").Direct.Published)
	}
}

// fixture.Env publishes poolers at the same step endpoints reports them at.
func TestPoolerPortStepMatchesFixture(t *testing.T) {
	if fixture.PoolerPortStep != PoolerPortStep {
		t.Fatalf("fixture.PoolerPortStep=%d, endpoint.PoolerPortStep=%d", fixture.PoolerPortStep, PoolerPortStep)
	}
}

// The admin principal carries its login name, and MDB_<ENGINE>_ROOT_USER
// overrides it where an engine reads that variable (MongoDB).
func TestAdminPrincipalNamesItsUser(t *testing.T) {
	d, err := Resolve(manifest(t), settings(t, "MDB_PUBLISH=direct\nMDB_MONGODB_ROOT_USER=dba\n"), Options{})
	if err != nil {
		t.Fatal(err)
	}
	admin := func(name string) string {
		for _, p := range find(t, d, name).Principals {
			if p.Role == "admin" {
				return p.User
			}
		}
		return ""
	}
	for name, want := range map[string]string{"pg": "postgres", "mysql": "root", "mariadb": "root", "mongodb": "dba"} {
		if got := admin(name); got != want {
			t.Errorf("%s admin user = %q, want %q", name, got, want)
		}
	}
}
