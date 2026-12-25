// pg-capacity는 표별 행 크기와 하루 행 수로 Postgres의 첫해 용량을 계산하고, 실제 증가량과 비교한다.
//
//	pg-capacity estimate <규모> [Helm 값 파일]     첫해 산정표. 값 파일의 볼륨이 산정값의 3배보다 작으면 1
//	pg-capacity compare <규모> <앞 CSV> <뒤 CSV>   sizes.sql을 두 번 실행한 결과로 하루 증가량을 비교. 14일이 안 되면 2
//
// 행 크기와 가정은 model.yaml, 결과와 근거는 docs/measurements/postgres-capacity.md에 있다.
package main

import (
	_ "embed"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
)

//go:embed model.yaml
var modelYAML []byte

var errUsage = errors.New("사용법: pg-capacity estimate <규모> [Helm 값 파일] | compare <규모> <앞 CSV> <뒤 CSV>")

func main() {
	small, err := run(os.Args[1:], os.Stdout)
	if err != nil {
		fmt.Fprintln(os.Stderr, "pg-capacity:", err)
		os.Exit(2)
	}
	if len(small) > 0 {
		fmt.Fprintln(os.Stderr, strings.Join(small, "\n"))
		os.Exit(1)
	}
}

// run은 결과를 out에 쓰고 산정값의 3배보다 작은 볼륨을 돌려준다.
func run(args []string, out io.Writer) ([]string, error) {
	if len(args) < 2 {
		return nil, errUsage
	}
	m, err := parseModel(modelYAML)
	if err != nil {
		return nil, err
	}
	s, ok := m.Scenarios[args[1]]
	if !ok {
		return nil, fmt.Errorf("model.yaml에 없는 규모: %s", args[1])
	}
	switch rest := args[2:]; {
	case args[0] == "estimate" && len(rest) <= 1:
		estimates := m.estimate(s)
		var volumes map[string]volume
		if len(rest) == 1 {
			if volumes, err = readVolumes(rest[0], m); err != nil {
				return nil, err
			}
		}
		writeEstimate(out, m, s, estimates, volumes)
		return tooSmall(m, estimates, volumes), nil
	case args[0] == "compare" && len(rest) == 2:
		before, err := readSizes(rest[0])
		if err != nil {
			return nil, err
		}
		after, err := readSizes(rest[1])
		if err != nil {
			return nil, err
		}
		rows, err := m.compare(s, before, after)
		if err != nil {
			return nil, err
		}
		writeComparison(out, rows)
		return nil, nil
	}
	return nil, errUsage
}
