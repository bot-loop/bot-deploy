// temporal-server는 인증서 주체별 권한 검사를 항상 켠 Temporal 서버다.
// 공식 cmd/server의 명령을 따르되 권한 검사를 끄거나 다른 것으로 바꾸는 설정이 있으면 시작하지 않는다.
// 결정과 이유는 docs/design/tasks/dp-tp-authz.md.
package main

import (
	"errors"
	"fmt"
	stdlog "log"
	"os"
	"path"
	"slices"
	"strconv"
	"strings"
	"text/template"
	_ "time/tzdata" // 이미지에 시간대 자료가 없을 때를 대비함

	"github.com/urfave/cli/v2"
	"go.temporal.io/server/common/authorization"
	"go.temporal.io/server/common/build"
	"go.temporal.io/server/common/config"
	"go.temporal.io/server/common/debug"
	"go.temporal.io/server/common/dynamicconfig"
	"go.temporal.io/server/common/headers"
	"go.temporal.io/server/common/log"
	"go.temporal.io/server/common/log/tag"
	"go.temporal.io/server/common/metrics"
	_ "go.temporal.io/server/common/persistence/sql/sqlplugin/mysql"
	_ "go.temporal.io/server/common/persistence/sql/sqlplugin/postgresql"
	_ "go.temporal.io/server/common/persistence/sql/sqlplugin/sqlite"
	"go.temporal.io/server/common/primitives"
	"go.temporal.io/server/temporal"

	"github.com/bot-loop/bot-deploy/temporal-server/authz"
)

func main() {
	// 공식 main은 플래그 오류를 버리고 0으로 끝남
	if err := buildCLI().Run(os.Args); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func buildCLI() *cli.App {
	app := cli.NewApp()
	app.Name = "temporal"
	app.Usage = "Temporal server"
	app.Version = headers.ServerVersion
	app.ArgsUsage = " "
	app.Flags = []cli.Flag{
		&cli.StringFlag{
			Name:    "root",
			Aliases: []string{"r"},
			Value:   ".",
			Usage:   "root directory of execution environment (deprecated)",
			EnvVars: []string{config.EnvKeyRoot},
		},
		&cli.StringFlag{
			Name:    "config",
			Aliases: []string{"c"},
			Value:   "config",
			Usage:   "config dir path relative to root (deprecated)",
			EnvVars: []string{config.EnvKeyConfigDir},
		},
		&cli.StringFlag{
			Name:    "env",
			Aliases: []string{"e"},
			Value:   "development",
			Usage:   "runtime environment (deprecated)",
			EnvVars: []string{config.EnvKeyEnvironment},
		},
		&cli.StringFlag{
			Name:    "zone",
			Aliases: []string{"az"},
			Usage:   "availability zone (deprecated)",
			EnvVars: []string{config.EnvKeyAvailabilityZone, config.EnvKeyAvailabilityZoneTypo},
		},
		&cli.StringFlag{
			Name:    "config-file",
			Usage:   "path to config file (absolute or relative to current working directory)",
			EnvVars: []string{config.EnvKeyConfigFile},
		},
	}
	app.Commands = []*cli.Command{
		{
			Name:      "validate-dynamic-config",
			Usage:     "Validate a dynamic config file[s] with known keys and types",
			ArgsUsage: "<file> ...",
			Action:    validateDynamicConfig,
		},
		{
			Name:      "render-config",
			Usage:     "Render server config template",
			ArgsUsage: " ",
			Action: func(c *cli.Context) error {
				cfg, err := config.Load(
					config.WithEnv(c.String("env")),
					config.WithConfigDir(c.String("config")),
					config.WithZone(c.String("zone")),
				)
				if err != nil {
					return fmt.Errorf("unable to load configuration: %w", err)
				}
				fmt.Println(cfg.String())
				return nil
			},
		},
		{
			Name:      "start",
			Usage:     "Start Temporal server",
			ArgsUsage: " ",
			Flags: []cli.Flag{
				&cli.StringFlag{
					Name:    "services",
					Aliases: []string{"s"},
					Usage:   "comma separated list of services to start. Deprecated",
					Hidden:  true,
				},
				&cli.StringSliceFlag{
					Name:    "service",
					Aliases: []string{"svc"},
					Value:   cli.NewStringSlice(temporal.DefaultServices...),
					Usage:   "service(s) to start",
					EnvVars: []string{"TEMPORAL_SERVICES"},
				},
			},
			Before: func(c *cli.Context) error {
				if c.Args().Len() > 0 {
					return errors.New("start command doesn't support arguments. Use --service flag instead")
				}
				if c.IsSet("config-file") && (c.IsSet("config") || c.IsSet("env") || c.IsSet("zone") || c.IsSet("root")) {
					return errors.New("can not use --config, --env, --zone, or --root with --config-file")
				}
				return nil
			},
			Action: start,
		},
	}
	return app
}

func validateDynamicConfig(c *cli.Context) error {
	report := template.Must(template.New("").Parse(
		"{{range .Errors}}  error: {{.}}\n{{end}}{{range .Warnings}}  warning: {{.}}\n{{end}}"))
	total := 0
	for _, name := range c.Args().Slice() {
		contents, err := os.ReadFile(name)
		if err != nil {
			return err
		}
		result := dynamicconfig.LoadYamlFile(contents)
		total += len(result.Errors)
		fmt.Println(name)
		if err := report.Execute(os.Stdout, result); err != nil {
			return err
		}
	}
	if total > 0 {
		return fmt.Errorf("%d total errors", total)
	}
	return nil
}

func start(c *cli.Context) error {
	services := c.StringSlice("service")
	if c.IsSet("services") {
		stdlog.Println("WARNING: --services flag is deprecated. Specify multiply --service flags instead.")
		services = strings.Split(c.String("services"), ",")
	}
	cfg, err := loadConfig(c)
	if err != nil {
		return fmt.Errorf("unable to load configuration: %w", err)
	}
	if err := checkStart(cfg, services, os.Getenv(config.EnvKeyAllowNoAuth)); err != nil {
		return err
	}

	logger := log.NewZapLogger(log.BuildZapLogger(cfg.Log))
	logger.Info("Build info.",
		tag.String("go-arch", build.InfoData.GoArch),
		tag.String("go-os", build.InfoData.GoOs),
		tag.String("go-version", build.InfoData.GoVersion),
		tag.Bool("cgo-enabled", build.InfoData.CgoEnabled),
		tag.String("server-version", headers.ServerVersion),
		tag.Bool("debug-mode", debug.Enabled),
	)

	// 거부 지표가 서버 지표와 같은 포트에서 나오게 핸들러 하나를 나눠 씀
	handler, err := metrics.MetricsHandlerFromConfig(logger, cfg.Global.Metrics)
	if err != nil {
		return fmt.Errorf("unable to create metrics handler: %w", err)
	}
	stopped := make(chan any)
	defer close(stopped)
	dynamicConfig, err := newDynamicConfig(cfg, logger, stopped, handler)
	if err != nil {
		return fmt.Errorf("unable to create dynamic config client: %w", err)
	}
	authorizer := authz.NewAuthorizer(logger, handler)
	logger.Info(fmt.Sprintf("authorizer=mtls subjects=%d", authz.Subjects()))

	s, err := temporal.NewServer(
		temporal.ForServices(services),
		temporal.WithConfig(cfg),
		temporal.WithLogger(logger),
		temporal.InterruptOn(temporal.InterruptCh()),
		temporal.WithAuthorizer(authorizer),
		temporal.WithClaimMapper(func(*config.Config) authorization.ClaimMapper { return authz.NewClaimMapper() }),
		temporal.WithCustomMetricsHandler(handler),
		temporal.WithDynamicConfigClient(dynamicConfig),
	)
	if err != nil {
		return fmt.Errorf("unable to create server: %w", err)
	}
	if err := s.Start(); err != nil {
		return fmt.Errorf("unable to start server: %w", err)
	}
	fmt.Fprintln(os.Stderr, "All services are stopped.")
	return nil
}

func loadConfig(c *cli.Context) (*config.Config, error) {
	switch {
	case c.IsSet("config-file"):
		return config.Load(config.WithConfigFile(c.String("config-file")))
	case c.IsSet("config") || c.IsSet("env") || c.IsSet("zone"):
		return config.Load(
			config.WithEnv(c.String("env")),
			config.WithConfigDir(path.Join(c.String("root"), c.String("config"))),
			config.WithZone(c.String("zone")),
		)
	default:
		return config.Load(config.WithEmbedded())
	}
}

func newDynamicConfig(
	cfg *config.Config, logger log.Logger, stopped <-chan any, handler metrics.Handler,
) (dynamicconfig.Client, error) {
	if cfg.DynamicConfigClient == nil {
		logger.Info("Dynamic config client is not configured. Using default values.")
		return dynamicconfig.NewNoopClient(), nil
	}
	file, err := dynamicconfig.NewFileBasedClientWithMetrics(cfg.DynamicConfigClient, logger, stopped, handler)
	if err != nil {
		return nil, err
	}
	return pinnedClient{file: file}, nil
}

// checkStart는 주체를 알 수 없는 접속을 받거나, 적은 대로 되지 않는 권한 설정이 있으면 이유를 돌려준다.
func checkStart(cfg *config.Config, services []string, allowNoAuth string) error {
	if allowNoAuth != "" {
		if allow, err := strconv.ParseBool(allowNoAuth); err != nil || allow {
			return fmt.Errorf("%s=%s: 권한 검사 없이 띄울 수 없음", config.EnvKeyAllowNoAuth, allowNoAuth)
		}
	}
	if a := cfg.Global.Authorization; a.Authorizer != "" || a.ClaimMapper != "" {
		return fmt.Errorf("global.authorization의 authorizer %q, claimMapper %q: 이 서버는 정해진 권한 검사만 씀. 두 값을 지워야 함",
			a.Authorizer, a.ClaimMapper)
	}
	internal := string(primitives.InternalFrontendService)
	if _, ok := cfg.Services[internal]; ok || slices.Contains(services, internal) {
		return errors.New("internal-frontend: 모든 접속에 시스템 관리자 권한을 주는 서비스라 띄울 수 없음")
	}
	frontend := cfg.Global.TLS.Frontend
	if !frontend.IsServerEnabled() {
		return errors.New("global.tls.frontend.server의 인증서와 키가 없음")
	}
	if !frontend.Server.RequireClientAuth {
		return errors.New("global.tls.frontend.server.requireClientAuth가 false: 주체를 알 수 없는 접속을 받게 됨")
	}
	cas := slices.Concat(frontend.Server.ClientCAFiles, frontend.Server.ClientCAData)
	if len(cas) == 0 || slices.Contains(cas, "") {
		return errors.New("global.tls.frontend.server의 clientCaFiles가 비어 있음")
	}
	if len(frontend.PerHostOverrides) > 0 {
		return errors.New("global.tls.frontend.hostOverrides: 호스트 이름별로 클라이언트 인증을 끌 수 있어 쓸 수 없음")
	}
	return nil
}
