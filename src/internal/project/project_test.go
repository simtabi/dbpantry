package project

import "testing"

func TestParseReadsTheLastLine(t *testing.T) {
	out := []byte("NOTICE: a hook said something\n{\"engine\":\"pg\",\"database\":\"shop\",\"secrets\":[{\"role\":\"shop_user\",\"file\":\"secrets/x\",\"action\":\"reused\"}],\"pooler\":{\"host\":\"pg-pooler\",\"port\":\"6432\"},\"block\":\"DB_HOST=pg\\n\"}\n\n")
	p, err := Parse(out)
	if err != nil || p.Database != "shop" || p.Pooler.Port != "6432" || p.Secrets[0].Action != "reused" || p.Block != "DB_HOST=pg\n" {
		t.Fatalf("%+v %v", p, err)
	}
	if _, err := Parse(nil); err == nil {
		t.Error("nothing printed is an error")
	}
}

// A project with a creator role (new-project --creator, design.md D-124)
// names it and lists its password file third; one without leaves it empty.
func TestParseReadsTheCreatorRole(t *testing.T) {
	p, err := Parse([]byte(`{"engine":"pg","owner":"shop_user","readonly":"shop_user_readonly","creator":"shop_user_creator","secrets":[{"role":"shop_user"},{"role":"shop_user_readonly"},{"role":"shop_user_creator","file":"secrets/pg_shop_user_creator_password.txt","action":"generated"}]}`))
	if err != nil || p.Creator != "shop_user_creator" || len(p.Secrets) != 3 || p.Secrets[2].Role != p.Creator {
		t.Fatalf("%+v %v", p, err)
	}
	p, err = Parse([]byte(`{"engine":"pg","owner":"shop_user","creator":null,"secrets":[{"role":"shop_user"},{"role":"shop_user_readonly"}]}`))
	if err != nil || p.Creator != "" || len(p.Secrets) != 2 {
		t.Fatalf("%+v %v", p, err)
	}
}
