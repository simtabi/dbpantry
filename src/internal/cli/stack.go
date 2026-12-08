package cli

import (
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"github.com/simtabi/dbpantry/src/internal/fixture"
)

// The stack: up, down, status, logs, forward, destroy, runtime, shell, tools.
// Every one runs what its make target ran (docs/reference/parity.tsv).

func (a *app) profilesFlag(c *cobra.Command) {
	c.Flags().StringVar(&a.profiles, "profiles", "", "profiles to run, e.g. pg,mysql,ui (default: $COMPOSE_PROFILES from make, else $PROFILES, else MDB_PROFILES, else pg,ui)")
}

func (a *app) upCmd() *cobra.Command {
	var overlay string
	var noDashboard bool
	cmd := &cobra.Command{
		Use:   "up",
		Short: "Boot the stack and wait until it is healthy (never touches data)",
		Long: `Validate the env file, render the templated files, generate the engine
services, boot the selected profiles and wait for health, then say how to
connect. --profile test boots them on tmpfs with durability off instead
(compose.test.yml): data is discarded on stop.

The dashboard is then left running in the background, on 127.0.0.1:8484 by
default, and up prints its sign-in link; dbpantry down stops it. Not with
--no-dashboard, MDB_DASHBOARD=off, or on CI (CI=true).`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			switch overlay {
			case "":
				if err := a.up(c); err != nil {
					return err
				}
				a.leaveDashboard(noDashboard)
				return nil
			case "test":
				if !a.dryRun {
					_, _ = a.stdout.Write([]byte("TEST PROFILE: data lives on tmpfs and is DISCARDED on stop.\n"))
				}
				up := []string{"scripts/runtime", "up"}
				for _, f := range fixture.ComposeFiles {
					up = append(up, "-f", f)
				}
				if err := a.runSteps(c,
					script("scripts/render-config"),
					step{Args: []string{"scripts/gen-compose"}, Quiet: true},
					script(up...),
				); err != nil {
					return err
				}
				a.leaveDashboard(noDashboard)
				return nil
			default:
				return usagef("--profile %q: the only overlay is test", overlay)
			}
		},
	}
	a.profilesFlag(cmd)
	cmd.Flags().StringVar(&overlay, "profile", "", "an overlay to boot with: test (tmpfs, durability off)")
	cmd.Flags().BoolVar(&noDashboard, "no-dashboard", false, "do not leave the dashboard running (also MDB_DASHBOARD=off)")
	return cmd
}

// up boots the stack: drawn as a tree on a terminal, the scripts' own
// output anywhere else. `start` runs it too.
func (a *app) up(c *cobra.Command) error {
	if a.formatted() {
		return a.upFormatted(c)
	}
	return a.runSteps(c,
		// Fills a missing secret from the store secrets.refs names; a value
		// that differs or a store that is down is a warning (design.md D-118).
		script("scripts/secrets-pull", "--heal"),
		// MDB_BACKUP_ENCRYPT=true with no public key gets its key pair here,
		// before check-env would refuse it (design.md D-113); silent otherwise.
		script("scripts/backup-key", "--heal"),
		script("scripts/check-env", "--quiet"),
		script("scripts/render-config"),
		step{Args: []string{"scripts/gen-compose"}, Quiet: true},
		// Re-issues a certificate whose SANs no longer cover the stack (the
		// pg-pooler SAN of D-69), with a live reload; silent otherwise.
		script("scripts/certs", "--heal"),
		// up -d --wait on Compose v2; podman-compose and nerdctl
		// compose have no --wait, so scripts/runtime polls health.
		script("scripts/runtime", "up"),
		script("scripts/exposure-notice"),
	)
}

func (a *app) downCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "down",
		Short: "Stop the stack (never touches data; deleting volumes is destroy)",
		Args:  cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			var err error
			if a.formatted() {
				err = a.downFormatted(c)
			} else {
				err = a.runSteps(c, script("scripts/runtime", "down"))
			}
			if err == nil && !a.dryRun {
				if root, rerr := a.root(); rerr == nil {
					a.stopDashboard(root)
				}
			}
			return err
		},
	}
}

func (a *app) statusCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "status",
		Short: "Show service status",
		Long: `Show every container of the stack, its state and its health check
(scripts/runtime status). The dashboard draws the same facts as badges; what
each one means, and what to do about it, is in docs/guides/statuses.md.`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error { return a.runSteps(c, script("scripts/runtime", "status")) },
	}
}

func (a *app) logsCmd() *cobra.Command {
	var follow bool
	var tail string
	cmd := &cobra.Command{
		Use:   "logs [SERVICE...]",
		Short: "Show service logs (followed, last 100 lines, by default)",
		RunE: func(c *cobra.Command, args []string) error {
			argv := []string{"scripts/runtime", "logs"}
			argv = append(argv, boolArg(follow, "-f")...)
			argv = append(argv, "--tail="+tail)
			return a.runSteps(c, script(append(argv, args...)...))
		},
	}
	cmd.Flags().BoolVarP(&follow, "follow", "f", true, "keep following new lines")
	cmd.Flags().StringVar(&tail, "tail", "100", "lines to show from the end of each log (all for every line)")
	return cmd
}

func (a *app) restartCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "restart SERVICE...",
		Short: "Restart services in place, keeping their data (a changed compose file needs up)",
		Args:  cobra.MinimumNArgs(1),
		RunE: func(c *cobra.Command, args []string) error {
			return a.runQuiet(c, "restart", quietStep{"Restart " + strings.Join(args, ", "), script(append([]string{"scripts/runtime", "restart"}, args...)...)})
		},
	}
}

// serviceCmd is start/stop/restart for one Compose service (dashboard Services ⋮).
func (a *app) serviceCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "service",
		Short: "Start, stop or restart one stack service (Compose)",
	}
	cmd.AddCommand(
		&cobra.Command{
			Use:   "start SERVICE...",
			Short: "Start existing stopped services (does not recreate; use up for that)",
			Args:  cobra.MinimumNArgs(1),
			RunE: func(c *cobra.Command, args []string) error {
				return a.runQuiet(c, "service start", quietStep{"Start " + strings.Join(args, ", "), script(append([]string{"scripts/runtime", "start"}, args...)...)})
			},
		},
		&cobra.Command{
			Use:   "stop SERVICE...",
			Short: "Stop services without removing containers or volumes",
			Args:  cobra.MinimumNArgs(1),
			RunE: func(c *cobra.Command, args []string) error {
				return a.runQuiet(c, "service stop", quietStep{"Stop " + strings.Join(args, ", "), script(append([]string{"scripts/runtime", "stop"}, args...)...)})
			},
		},
		&cobra.Command{
			Use:   "restart SERVICE...",
			Short: "Restart services in place (same as dbpantry restart)",
			Args:  cobra.MinimumNArgs(1),
			RunE: func(c *cobra.Command, args []string) error {
				return a.runQuiet(c, "restart", quietStep{"Restart " + strings.Join(args, ", "), script(append([]string{"scripts/runtime", "restart"}, args...)...)})
			},
		},
	)
	return cmd
}

func (a *app) forwardCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "forward [SERVICE...]",
		Short: "Reach the services from this machine (Kubernetes: kubectl port-forward)",
		RunE: func(c *cobra.Command, args []string) error {
			return a.runSteps(c, script(append([]string{"scripts/runtime", "forward"}, args...)...))
		},
	}
}

func (a *app) destroyCmd() *cobra.Command {
	var volume, confirm string
	var all, recovery bool
	cmd := &cobra.Command{
		Use:   "destroy (--volume NAME | --all)",
		Short: "Delete data volumes, keeping recovery repositories unless asked (typed confirmation)",
		Long: `Delete one data volume (--volume) or every one (--all). Recovery repositories
(PITR) are kept unless --include-recovery. The script asks for the volume name,
or DESTROY ALL; --confirm answers it, and --yes never does.`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			if (volume == "") == !all {
				return usagef("name one volume with --volume, or pass --all")
			}
			argv := []string{"scripts/destroy"}
			if all {
				argv = append(argv, "--all")
			} else {
				argv = append(argv, "--volume", volume)
			}
			argv = append(argv, boolArg(recovery, "--include-recovery")...)
			in, err := a.confirmed("destroy", confirm, false)
			if err != nil {
				return err
			}
			return a.runSteps(c, step{Args: argv, Input: in})
		},
	}
	cmd.Flags().StringVar(&volume, "volume", "", "the data volume to delete")
	cmd.Flags().BoolVar(&all, "all", false, "delete every data volume of the project")
	cmd.Flags().BoolVar(&recovery, "include-recovery", false, "delete the recovery repositories too")
	cmd.Flags().StringVar(&confirm, "confirm", "", "the typed confirmation: the volume name, or DESTROY ALL")
	return cmd
}

func (a *app) runtimeCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "runtime",
		Short: "The detected container runtime, Compose implementation and backend",
	}
	info := &cobra.Command{
		Use:   "info",
		Short: "What was detected, and why (CONTAINER_RUNTIME= to force)",
		Args:  cobra.NoArgs,
		RunE:  func(c *cobra.Command, _ []string) error { return a.runSteps(c, script("scripts/runtime", "info")) },
	}
	name := &cobra.Command{
		Use:   "name",
		Short: "The container runtime: docker, podman or nerdctl",
		Args:  cobra.NoArgs,
		RunE:  func(c *cobra.Command, _ []string) error { return a.runSteps(c, script("scripts/runtime", "name")) },
	}
	backend := &cobra.Command{
		Use:   "backend",
		Short: "The deployment backend: compose, kubernetes or incus",
		Args:  cobra.NoArgs,
		RunE:  func(c *cobra.Command, _ []string) error { return a.runSteps(c, script("scripts/runtime", "backend")) },
	}
	cmd.AddCommand(info, name, backend)
	return cmd
}

func (a *app) shellCmd() *cobra.Command {
	var user string
	cmd := &cobra.Command{
		Use:   "shell ENGINE [--user NAME] | shell SERVICE -- COMMAND [ARG...]",
		Short: "Open an engine's client, or run a command, in its container (make psql, mysql, mongo, ...)",
		Long: `With an engine alone, open its own client as its admin user, or as --user
(scripts/client). How each client starts and authenticates is its family's
hook_client; the admin password is read inside the container, so it reaches
no host command line. With -- COMMAND, run that command in the service's
container with a terminal when there is one (scripts/runtime exec).`,
		Args: func(c *cobra.Command, args []string) error {
			switch {
			case c.ArgsLenAtDash() == -1 && len(args) == 1:
				return nil
			case c.ArgsLenAtDash() == 1 && len(args) >= 2 && user == "":
				return nil
			}
			return usagef("usage: dbpantry shell ENGINE [--user NAME], or dbpantry shell SERVICE -- COMMAND [ARG...]")
		},
		RunE: func(c *cobra.Command, args []string) error {
			if c.ArgsLenAtDash() == -1 {
				argv := []string{"scripts/client", args[0]}
				if user != "" {
					argv = append(argv, user)
				}
				return a.runSteps(c, script(argv...))
			}
			return a.runSteps(c, script(append([]string{"scripts/runtime", "exec"}, args...)...))
		},
	}
	cmd.Flags().StringVar(&user, "user", "", "log in as this user instead of the engine's admin (it is asked for its password)")
	return cmd
}

func (a *app) toolsCmd() *cobra.Command {
	var image string
	cmd := &cobra.Command{
		Use:   "tools",
		Short: "Open the cli image: database tools that need no server, on the stack's network",
		Args:  cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			root, err := a.root()
			if err != nil {
				return err
			}
			project, err := a.libValue(c.Context(), root, ". scripts/runtime-lib.sh && mdb_project_name")
			if err != nil {
				return err
			}
			if image == "" {
				prefix, err := a.libValue(c.Context(), root, ". scripts/env-lib.sh && mdb_image_prefix")
				if err != nil {
					return err
				}
				image = prefix + "/dbpantry-cli:dev"
			}
			return a.runSteps(c, script("scripts/runtime", "ctr", "run", "--rm", "-it",
				"--network", project+"_net",
				"-v", filepath.Join(a.home(root), "certs")+":/certs:ro",
				"-v", filepath.Join(a.home(root), "backups")+":/work/backups",
				image))
		},
	}
	cmd.Flags().StringVar(&image, "image", "", "the cli image (default: <MDB_IMAGE_PREFIX>/dbpantry-cli:dev)")
	return cmd
}
