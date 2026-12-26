package cli

import (
	"fmt"
	"os"
	"strings"

	"github.com/spf13/cobra"
)

// Topology (ha, pooler), security (certs, secrets, images) and development
// (verify, dev). Each wraps the script its make target ran, except pooler
// sync (refactor plan §14, N8), which restarts a Compose service.

func (a *app) haCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "ha",
		Short: "The Patroni cluster: status, controlled failover, replica rebuild",
	}
	var node, confirm string
	status := &cobra.Command{
		Use:   "status",
		Short: "Show cluster topology and replication lag",
		Args:  cobra.NoArgs,
		RunE:  func(c *cobra.Command, _ []string) error { return a.runSteps(c, script("scripts/ha", "status")) },
	}
	failover := &cobra.Command{
		Use:   "failover [--node NODE]",
		Short: "Controlled switchover to another node (typed confirmation: the cluster name)",
		Args:  cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			in, err := a.confirmed("cluster", confirm, false)
			if err != nil {
				return err
			}
			return a.runSteps(c, step{Args: append([]string{"scripts/ha", "failover"}, strArg(c, "node", node)...), Input: in})
		},
	}
	failover.Flags().StringVar(&node, "node", "", "the node to promote (default: Patroni chooses)")
	reinit := &cobra.Command{
		Use:   "reinit --node NODE",
		Short: "Rebuild one replica from the current leader (typed confirmation: the node)",
		Args:  cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			in, err := a.confirmed("node", confirm, false)
			if err != nil {
				return err
			}
			return a.runSteps(c, step{Args: []string{"scripts/ha", "reinit", "--node", node}, Input: in})
		},
	}
	reinit.Flags().StringVar(&node, "node", "", "the replica to rebuild")
	for _, c := range []*cobra.Command{failover, reinit} {
		c.Flags().StringVar(&confirm, "confirm", "", "the typed confirmation the script asks for")
	}
	cmd.AddCommand(status, failover, reinit)
	return cmd
}

func (a *app) poolerCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "pooler",
		Short: "The engines' connection poolers",
	}
	sync := &cobra.Command{
		Use:   "sync ENGINE",
		Short: "Make the engine's pooler see users created or changed since it started",
		Long: `ProxySQL cannot look a credential up on demand: it mirrors the server's
password verifiers when it starts (config/proxysql/bootstrap.sh). A user that
new-project creates, or a password that rotation changes, afterwards cannot
log in through it until it mirrors again. sync restarts the engine's pooler
when it mirrors at start (its descriptor names MDB_ENGINE_POOLER_BOOTSTRAP)
and is running; pgBouncer looks credentials up per login and needs nothing.
Compose and Kubernetes backends (a rollout restart there, design.md D-130).`,
		Args: cobra.ExactArgs(1),
		RunE: func(c *cobra.Command, args []string) error { return a.syncPooler(c, args[0], false) },
	}
	cmd.AddCommand(sync)
	return cmd
}

// syncPooler restarts eng's pooler when it mirrors credentials at start and
// is running. quiet (after new-project or rotation) says nothing when there
// is nothing to do.
func (a *app) syncPooler(c *cobra.Command, eng string, quiet bool) error {
	m, root, err := a.manifest()
	if err != nil {
		return err
	}
	e, ok := m.Engine(eng)
	if !ok {
		return usagef("no engine %q in engines/", eng)
	}
	say := func(format string, v ...any) error {
		if quiet {
			return nil
		}
		_, err := fmt.Fprintf(a.stdout, format+"\n", v...)
		return err
	}
	if e.Pooler == nil {
		if quiet {
			return nil
		}
		return usagef("%s has no pooler", e.Name)
	}
	if e.Descriptor["MDB_ENGINE_POOLER_BOOTSTRAP"] == "" {
		return say("%s looks credentials up on each login; nothing to sync", e.Pooler.Service)
	}
	s, err := a.settings(root)
	if err != nil {
		return err
	}
	backend := s.Effective("MDB_BACKEND")
	if backend != "" && backend != "compose" && backend != "kubernetes" {
		if quiet {
			return nil
		}
		return usagef("pooler sync runs on the compose and kubernetes backends only (MDB_BACKEND=%s)", backend)
	}
	running := ". scripts/runtime-lib.sh && mdb_service_running " + shellQuote(e.Pooler.Service) + " && echo yes || true"
	restart := step{Args: []string{"scripts/runtime", "compose", "restart", e.Pooler.Service}, Quiet: true}
	if backend == "kubernetes" {
		// The pooler's Deployment, through the backend (design.md D-130).
		running = ". scripts/backend-lib.sh && mdb_be_running | grep -qx " + shellQuote(e.Pooler.Service) + " && echo yes || true"
		restart = step{Args: []string{"scripts/runtime", "restart", e.Pooler.Service}, Quiet: true}
	}
	if !a.dryRun {
		out, err := a.libValue(c.Context(), root, running)
		if err != nil {
			return err
		}
		if strings.TrimSpace(out) != "yes" {
			return say("%s is not running; it mirrors when it starts", e.Pooler.Service)
		}
	}
	if err := a.runSteps(c, restart); err != nil {
		return err
	}
	if !a.dryRun {
		_, err = fmt.Fprintf(a.stdout, "restarted %s; it mirrors the server's users as it starts\n", e.Pooler.Service)
	}
	return err
}

func (a *app) certsCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "certs",
		Short: "The toolkit CA and the engines' server certificates",
	}
	initCmd := &cobra.Command{
		Use:   "init",
		Short: "Create the toolkit CA and per-engine server certificates",
		Args:  cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			return a.runQuiet(c, "certs init", quietStep{"Create the CA and the server certificates", script("scripts/certs")})
		},
	}
	renew := &cobra.Command{
		Use:   "renew",
		Short: "Rotate the server certificates with a live reload (no downtime)",
		Args:  cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			return a.runQuiet(c, "certs renew", quietStep{"Rotate the server certificates", script("scripts/certs-renew")})
		},
	}
	trust := &cobra.Command{
		Use:   "trust",
		Short: "Trust the web CA in this machine's store, so browsers accept the UIs (asks for your password)",
		Long: `Install the home's web CA root (certs/web/root.crt) in this machine's trust
store, so browsers accept https://*.db.localhost without a warning
(scripts/certs --trust, design.md D-112): the login keychain on macOS, the
system store (through sudo) and every browser's own store on Linux, the Windows
user store under WSL. On Linux the browsers' stores are Chromium's and each
Firefox profile's, those of snaps and flatpaks included (design.md D-158); they
need certutil, and a browser that has never been started has none yet. The CA
can sign for localhost names only. Run it once per home; a second run changes
nothing.`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error { return a.runSteps(c, script("scripts/certs", "--trust")) },
	}
	untrust := &cobra.Command{
		Use:   "untrust",
		Short: "Remove the web CA from this machine's trust store",
		Args:  cobra.NoArgs,
		RunE:  func(c *cobra.Command, _ []string) error { return a.runSteps(c, script("scripts/certs", "--untrust")) },
	}
	list := &cobra.Command{
		Use:   "list",
		Short: "List every dbpantry web CA this machine trusts",
		Args:  cobra.NoArgs,
		RunE:  func(c *cobra.Command, _ []string) error { return a.runSteps(c, script("scripts/certs", "--list")) },
	}
	var yes bool
	var confirm string
	prune := &cobra.Command{
		Use:   "prune",
		Short: "Remove the dbpantry web CAs this machine trusts that are not this home's (typed confirmation: PRUNE)",
		Long: `Remove every dbpantry web CA from this machine's trust store except this
home's (scripts/certs --prune, design.md D-147): the ones left by a deleted
home, a demo or a regenerated CA. It lists them and asks for PRUNE;
--confirm=PRUNE answers it. Only certificates dbpantry made are touched. If
another home still uses one, run certs trust there again. certs untrust
removes this home's.`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			in, err := a.confirmed("PRUNE", confirm, yes)
			if err != nil {
				return err
			}
			return a.runSteps(c, step{Args: append([]string{"scripts/certs", "--prune"}, boolArg(yes, "--yes")...), Input: in})
		},
	}
	prune.Flags().BoolVar(&yes, "yes", false, "skip the prompt")
	prune.Flags().StringVar(&confirm, "confirm", "", "the typed confirmation: PRUNE")
	cmd.AddCommand(initCmd, renew, trust, untrust, list, prune)
	return cmd
}

func (a *app) secretsCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "secrets",
		Short: "Database passwords and secret files",
	}
	var yes bool
	var confirm, engine string
	rotate := &cobra.Command{
		Use:   "rotate",
		Short: "Rotate database passwords and secret files, applied live (typed confirmation: ROTATE)",
		Long: `Rotate every database password and secret file and apply them to the running
servers (scripts/rotate-secrets). --engine limits it to one engine: its
superuser and every project role on it. The script asks for ROTATE;
--confirm=ROTATE answers it. --yes is make rotate-secrets YES=1, kept for
compatibility. Poolers that mirror credentials at start are then restarted
(pooler sync).`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			in, err := a.confirmed("ROTATE", confirm, yes)
			if err != nil {
				return err
			}
			args := append([]string{"scripts/rotate-secrets"}, boolArg(yes, "--yes")...)
			if engine != "" {
				args = append(args, "--engine", engine)
			}
			if err := a.runSteps(c, step{Args: args, Input: in}); err != nil {
				return err
			}
			m, _, err := a.manifest()
			if err != nil {
				return err
			}
			for _, e := range m.Implemented() {
				if engine != "" && e.Name != engine {
					continue
				}
				if err := a.syncPooler(c, e.Name, true); err != nil {
					return err
				}
			}
			return nil
		},
	}
	rotate.Flags().BoolVar(&yes, "yes", false, "skip the prompt (make rotate-secrets YES=1)")
	rotate.Flags().StringVar(&confirm, "confirm", "", "the typed confirmation: ROTATE")
	rotate.Flags().StringVar(&engine, "engine", "", "rotate only this engine's passwords (pg, mysql or mariadb)")
	pull := &cobra.Command{
		Use:   "pull",
		Short: "Fill secrets/ from the 1Password, Vault or SOPS references in secrets.refs",
		Long: `Fetches each secret $MDB_HOME/secrets.refs names (scripts/secrets-pull,
design.md D-118): op://VAULT/ITEM/FIELD through op read, vault://MOUNT/PATH#FIELD
through vault kv get, sops://FILE#KEY through sops decrypt. A missing file is
written; a file whose value differs from the store is left alone, because the
engines still hold it, and the command exits 3: dbpantry secrets rotate applies
the store's value to the engine and then to the file. up runs it with --heal.`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			return a.runQuiet(c, "secrets pull", quietStep{"Fetch the secrets secrets.refs names", script("scripts/secrets-pull")})
		},
	}
	cmd.AddCommand(rotate, pull)
	return cmd
}

func (a *app) imagesCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "images",
		Short: "Build and scan the images: engines, cli, caddy, pgbouncer, patroni",
	}
	build := &cobra.Command{
		Use:   "build [IMAGE...]",
		Short: "Build images for this architecture: engines, cli, caddy, pgbouncer, patroni (default: all)",
		RunE: func(c *cobra.Command, args []string) error {
			if a.formatted() && !a.verboseOn() {
				return a.buildFormatted(c, args)
			}
			return a.runSteps(c, script(append([]string{"scripts/build"}, args...)...))
		},
	}
	scan := &cobra.Command{
		Use:   "scan [IMAGE]",
		Short: "Scan built images for vulnerabilities, every image by default (honours .trivyignore.yaml)",
		Args:  cobra.MaximumNArgs(1),
		RunE: func(c *cobra.Command, args []string) error {
			return a.runQuiet(c, "images scan", quietStep{"Scan the images for vulnerabilities", script(append([]string{"scripts/scan"}, args...)...)})
		},
	}
	cmd.AddCommand(build, scan)
	return cmd
}

func (a *app) verifyCmd() *cobra.Command {
	var fast, structure bool
	var checks, tags string
	cmd := &cobra.Command{
		Use:   "verify",
		Short: "Run the acceptance harness (spec section 18 as scripts)",
		Long: `Run the acceptance harness (scripts/verify/run.sh). --checks 21,28 or
--tags pg,backup narrow it; --fast runs the inner-loop subset (tag fast);
--structure validates the harness itself and runs no check.`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			if structure {
				return a.runSteps(c, script("scripts/verify/run.sh", "--structure-only"))
			}
			if fast {
				tags = "fast"
			}
			// The flags default to the harness's own variables, so
			// `VERIFY_TAGS=pg dbpantry verify` and `make verify TAGS=pg` agree.
			if checks == "" {
				checks = a.env("VERIFY_CHECKS")
			}
			if tags == "" {
				tags = a.env("VERIFY_TAGS")
			}
			return a.runSteps(c, step{Args: []string{"scripts/verify/run.sh"},
				Env: []string{"VERIFY_CHECKS=" + checks, "VERIFY_TAGS=" + tags}})
		},
	}
	cmd.Flags().BoolVar(&fast, "fast", false, "the inner-loop subset (checks tagged fast)")
	cmd.Flags().BoolVar(&structure, "structure", false, "validate the harness only")
	cmd.Flags().StringVar(&checks, "checks", "", "only these checks, e.g. 21,28")
	cmd.Flags().StringVar(&tags, "tags", "", "only checks carrying one of these tags, e.g. pg,backup")
	return cmd
}

func (a *app) devCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "dev",
		Short: "Development tools for this repository",
	}
	lint := &cobra.Command{
		Use:   "lint",
		Short: "shellcheck every script in the repository",
		Args:  cobra.NoArgs,
		RunE:  func(c *cobra.Command, _ []string) error { return a.runSteps(c, script("scripts/lint.sh")) },
	}
	notes := &cobra.Command{
		Use:   "release-notes VERSION",
		Short: "Print one version's CHANGELOG section (or Unreleased), the body of its GitHub release",
		Args:  cobra.ExactArgs(1),
		RunE: func(c *cobra.Command, args []string) error {
			return a.runSteps(c, script("scripts/release-notes", args[0]))
		},
	}
	cmd.AddCommand(lint, notes)
	return cmd
}

func (a *app) watchCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "watch",
		Short: "Check once for what must not fail silently, and alert on each problem (exit 1 when any)",
		Long: `One pass over the stack (scripts/watch, design.md D-114): engines in the
active profiles that are down or unhealthy, backups older than
MDB_ALERT_BACKUP_MAX_AGE_HOURS, certificates expiring within MDB_ALERT_CERT_DAYS,
and a backup disk below MDB_ALERT_DISK_MIN_FREE_PCT. Each problem is an alert to
MDB_ALERT_WEBHOOK_URL (scripts/alert). Exits 1 when it raised any, so a
scheduler can tell. Schedule it with cron, a systemd timer or launchd.`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error { return a.runSteps(c, script("scripts/watch")) },
	}
}

// hostInstallArgs builds the scripts/install-host argv for this binary.
func hostInstallArgs(user, printOnly, uninstall bool) ([]string, error) {
	exe, err := os.Executable()
	if err != nil {
		return nil, err
	}
	args := []string{"scripts/install-host", "--bin", exe}
	if user {
		args = append(args, "--user")
	}
	if printOnly {
		args = append(args, "--print")
	}
	if uninstall {
		args = append(args, "--uninstall")
	}
	return args, nil
}

func (a *app) installCmd() *cobra.Command {
	var user, printOnly bool
	cmd := &cobra.Command{
		Use:   "install",
		Short: "Start the stack at boot, run watch every 15 minutes and backup verify daily (systemd or launchd)",
		Long: `Writes and enables units for this home (scripts/install-host, design.md D-117):
the stack starts at boot and stops at shutdown, dbpantry watch runs every 15
minutes, and dbpantry backup verify daily at 04:30. Linux gets systemd system
units through sudo, running as you (--user writes your own user units instead);
macOS gets launchd agents in ~/Library/LaunchAgents. The units name this binary,
the home and the kit by absolute path and hold no secret. Run it again after
moving the binary; --print shows the units and changes nothing.`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			args, err := hostInstallArgs(user, printOnly, false)
			if err != nil {
				return err
			}
			return a.runSteps(c, script(args...))
		},
	}
	cmd.Flags().BoolVar(&user, "user", false, "systemd user units, no sudo (Linux)")
	cmd.Flags().BoolVar(&printOnly, "print", false, "show the units; write and enable nothing")
	return cmd
}

func (a *app) uninstallCmd() *cobra.Command {
	var user bool
	cmd := &cobra.Command{
		Use:   "uninstall",
		Short: "Stop, disable and remove the units dbpantry install wrote for this home",
		Long: `Removes exactly the boot and schedule units dbpantry install wrote for this
home's project (scripts/install-host --uninstall). The stack keeps running and
no data is touched; use dbpantry down to stop it.`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			args, err := hostInstallArgs(user, false, true)
			if err != nil {
				return err
			}
			return a.runSteps(c, script(args...))
		},
	}
	cmd.Flags().BoolVar(&user, "user", false, "the systemd user units (Linux)")
	return cmd
}
