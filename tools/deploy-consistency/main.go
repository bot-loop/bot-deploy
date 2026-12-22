// deploy-consistency는 helm template과 docker compose config의 결과에서 컨테이너별 이미지와
// 환경 변수 키를 뽑아 versions.yaml, config/<서비스>.schema.json과 같은지 검사한다.
// 두 대상의 짝은 services.yaml에 있고, 목록에 없는 컨테이너가 렌더링되면 실패한다.
package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"slices"
	"strings"
)

// target은 배포 대상 하나의 두 렌더링이다.
type target struct {
	name      string
	helmFiles []string
	envFiles  []string
}

// 회사 값의 빈칸은 렌더링이 거부하므로 예시 값 파일을 덧댄다.
var targets = []target{
	{"company", []string{"values-company.yaml", "tests/fixtures/values/company-site.yaml"},
		[]string{"env/company.env", "tests/fixtures/compose/company-site.env"}},
	{"local", []string{"values-local.yaml"}, []string{"env/local.env"}},
}

func check(root string) ([]string, error) {
	images, err := readImages(root)
	if err != nil {
		return nil, err
	}
	reg, err := readRegistry(root, images)
	if err != nil {
		return nil, err
	}
	schemas, err := readSchemas(root)
	if err != nil {
		return nil, err
	}
	found := compareSchemaFiles(reg, schemas)

	// 두 대상에서 같은 문구는 한 줄로 합친다.
	var order []string
	seenIn := map[string][]string{}
	var failed []error
	for _, t := range targets {
		helm, helmErr := renderHelm(root, t.helmFiles)
		compose, composeErr := renderCompose(root, t.envFiles)
		if err := errors.Join(helmErr, composeErr); err != nil {
			failed = append(failed, err)
			continue
		}
		for _, line := range compare(reg, images, schemas, map[side][]unit{helmSide: helm, composeSide: compose}) {
			if seenIn[line] == nil {
				order = append(order, line)
			}
			if !slices.Contains(seenIn[line], t.name) {
				seenIn[line] = append(seenIn[line], t.name)
			}
		}
	}
	for _, line := range order {
		found = append(found, fmt.Sprintf("%s (%s)", line, strings.Join(seenIn[line], ", ")))
	}
	return found, errors.Join(failed...)
}

// run은 종료 코드를 돌려준다. 0 통과, 1 불일치 발견, 2 검사 실패.
func run(args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("deploy-consistency", flag.ContinueOnError)
	flags.SetOutput(stderr)
	root := flags.String("root", ".", "저장소 루트")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if flags.NArg() > 0 {
		fmt.Fprintf(stderr, "deploy-consistency: 알 수 없는 인자: %v\n", flags.Args())
		return 2
	}
	found, err := check(*root)
	for _, line := range found {
		fmt.Fprintln(stderr, line)
	}
	if err != nil {
		fmt.Fprintln(stderr, "deploy-consistency:", err)
		return 2
	}
	if len(found) > 0 {
		fmt.Fprintf(stderr, "deploy-consistency: 불일치 %d건\n", len(found))
		return 1
	}
	fmt.Fprintln(stdout, "deploy-consistency: 통과")
	return 0
}

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}
