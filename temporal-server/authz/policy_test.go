package authz

import (
	"maps"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"

	"go.temporal.io/api/taskqueue/v1"
	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/server/common/authorization"
)

const reflectionAPI = "/grpc.reflection.v1.ServerReflection/ServerReflectionInfo"

func grantsOf(cn string) []Grant { return subjects[cn] }

func wantDecision(t *testing.T, grants []Grant, target *authorization.CallTarget, wantRole Role, want Reason) {
	t.Helper()
	role, reason := Decide(grants, target)
	if role != wantRole || reason != want {
		t.Errorf("%s 네임스페이스 %q: 역할 %s, 이유 %q. 기대값 %s, %q", target.APIName, target.Namespace, role, reason, wantRole, want)
	}
}

func TestUnknownAPIDenied(t *testing.T) {
	for cn, grants := range subjects {
		for _, api := range []string{
			workflowPrefix + "NoSuchMethod",
			"/temporal.api.nosuchservice.v1.NoSuchService/StartWorkflowExecution",
			reflectionAPI,
			"/grpc.reflection.v1alpha.ServerReflection/ServerReflectionInfo",
			"/grpc.health.v1.Health/Watch",
			"StartWorkflowExecution",
			"",
		} {
			wantDecision(t, grants, &authorization.CallTarget{APIName: api, Namespace: "bot-runtime"}, grants[0].Role, ReasonUnknownAPI)
		}
		if role, reason := Decide(grants, nil); role != grants[0].Role || reason != ReasonUnknownAPI {
			t.Errorf("%s: 대상이 없는 요청의 이유 %q", cn, reason)
		}
	}
}

func TestWorkerCannotTerminate(t *testing.T) {
	for _, name := range []string{
		"TerminateWorkflowExecution", "RequestCancelWorkflowExecution", "DeleteWorkflowExecution", "ResetWorkflowExecution",
		"StartBatchOperation", "StartWorkflowExecution", "SignalWorkflowExecution", "SignalWithStartWorkflowExecution",
		"ExecuteMultiOperation", "RespondActivityTaskCompletedById",
	} {
		api := workflowPrefix + name
		if !knownAPIs.has(api) {
			t.Errorf("서버에 없는 이름: %s", api)
		}
		wantDecision(t, grantsOf("bot-worker"), &authorization.CallTarget{APIName: api, Namespace: "bot-runtime"}, RoleWorker, ReasonAPINotAllowed)
	}
	wantDecision(t, grantsOf("bot-dispatcher"), &authorization.CallTarget{APIName: terminateAPI, Namespace: "bot-runtime"}, RoleDispatcher, ReasonAPINotAllowed)
	// 같은 요청이 운영자에게는 허용되므로 위 거부가 이름을 잘못 적은 결과가 아님
	wantDecision(t, grantsOf("temporal-web"), &authorization.CallTarget{APIName: terminateAPI, Namespace: "bot-runtime"}, RoleOperator, "")
}

func TestOtherNamespaceDenied(t *testing.T) {
	request := &workflowservice.PollWorkflowTaskQueueRequest{TaskQueue: &taskqueue.TaskQueue{Name: "core"}}
	poll := workflowPrefix + "PollWorkflowTaskQueue"
	list := workflowPrefix + "ListWorkflowExecutions"
	for _, namespace := range []string{"ontology", "temporal-system", "Bot-runtime", ""} {
		wantDecision(t, grantsOf("bot-worker"), &authorization.CallTarget{APIName: poll, Namespace: namespace}, RoleWorker, ReasonNamespace)
		wantDecision(t, grantsOf("bot-dispatcher"), &authorization.CallTarget{APIName: list, Namespace: namespace}, RoleDispatcher, ReasonNamespace)
		wantDecision(t, grantsOf("temporal-web"), &authorization.CallTarget{APIName: list, Namespace: namespace}, RoleOperator, "")
	}
	wantDecision(t, grantsOf("bot-worker"), &authorization.CallTarget{APIName: poll, Namespace: "bot-runtime", Request: request}, RoleWorker, "")
	// 네임스페이스가 없는 공통 API
	for api := range commonAPIs {
		wantDecision(t, grantsOf("bot-worker"), &authorization.CallTarget{APIName: api}, RoleWorker, "")
	}
}

func TestSeveralGrants(t *testing.T) {
	both := []Grant{
		{Role: RoleDispatcher, Namespaces: []string{"bot-runtime"}},
		{Role: RoleWorker, Namespaces: []string{"ontology"}},
	}
	poll := workflowPrefix + "PollWorkflowTaskQueue"
	for _, tc := range []struct {
		api, namespace string
		role           Role
		reason         Reason
	}{
		{poll, "ontology", RoleWorker, ""},
		// 역할과 네임스페이스는 한 Grant 안에서 함께 맞아야 함
		{poll, "bot-runtime", RoleWorker, ReasonNamespace},
		{workflowPrefix + "ListSchedules", "ontology", RoleDispatcher, ReasonNamespace},
		{terminateAPI, "ontology", RoleDispatcher, ReasonAPINotAllowed},
	} {
		wantDecision(t, both, &authorization.CallTarget{
			APIName: tc.api, Namespace: tc.namespace, Request: &workflowservice.PollWorkflowTaskQueueRequest{},
		}, tc.role, tc.reason)
	}
	wantDecision(t, []Grant{{Role: "typo"}}, &authorization.CallTarget{APIName: poll}, "typo", ReasonAPINotAllowed)
}

func TestEveryAPIIsClassified(t *testing.T) {
	content, err := os.ReadFile("testdata/system-only.txt")
	if err != nil {
		t.Fatal(err)
	}
	systemOnly := apiSet{}
	for _, name := range strings.Fields(string(content)) {
		if systemOnly.has(name) {
			t.Errorf("system-only.txt에 두 번 있음: %s", name)
		}
		systemOnly[name] = struct{}{}
	}
	listed := union(commonAPIs, dispatcherAPIs, workerAPIs, operatorAPIs, adminAPIs)
	for _, api := range slices.Sorted(maps.Keys(union(knownAPIs, listed, systemOnly))) {
		switch {
		case !knownAPIs.has(api):
			t.Errorf("서버에 없는 이름: %s", api)
		case listed.has(api) && systemOnly.has(api):
			t.Errorf("허용 목록과 system-only.txt에 모두 있음: %s", api)
		case !listed.has(api) && !systemOnly.has(api):
			t.Errorf("어느 역할이 부를지 정하지 않은 API: %s", api)
		}
	}
	for api := range knownAPIs {
		wantDecision(t, grantsOf("temporal-worker"), &authorization.CallTarget{APIName: api}, RoleSystem, "")
	}
}

// 문서의 표와 코드가 같은지. 코드만 넓히는 변경이 문서 검토를 거치게 함
func TestPolicyMatchesDocument(t *testing.T) {
	content, err := os.ReadFile("../../docs/design/temporal.md")
	if err != nil {
		t.Fatal(err)
	}
	_, section, ok := strings.Cut(string(content), "\n## 권한\n")
	if !ok {
		t.Fatal("「권한」 절이 없음")
	}
	section, _, _ = strings.Cut(section, "\n## ")
	table, lists, ok := strings.Cut(section, "\n### 역할별 API\n")
	if !ok {
		t.Fatal("「역할별 API」 절이 없음")
	}

	documented := map[string][]Grant{}
	for _, row := range regexp.MustCompile("(?m)^\\| `([^`]+)` \\| `([^`]+)` \\| ([^|]+) \\|").FindAllStringSubmatch(table, -1) {
		grant := Grant{Role: Role(row[2])}
		if row[3] != "모두" {
			for _, name := range strings.Split(row[3], ", ") {
				grant.Namespaces = append(grant.Namespaces, strings.Trim(name, "`"))
			}
		}
		documented[row[1]] = append(documented[row[1]], grant)
	}
	if !maps.EqualFunc(documented, subjects, func(a, b []Grant) bool {
		return slices.EqualFunc(a, b, func(a, b Grant) bool { return a.Role == b.Role && slices.Equal(a.Namespaces, b.Namespaces) })
	}) {
		t.Errorf("주체 표\n문서 %v\n코드 %v", documented, subjects)
	}

	lists, _, _ = strings.Cut(lists, "\n### ")
	got := map[string]apiSet{}
	for _, part := range strings.Split(lists, "\n#### ")[1:] {
		title, body, _ := strings.Cut(part, "\n")
		set := apiSet{}
		for _, line := range strings.Split(body, "\n") {
			label, names, ok := strings.Cut(strings.TrimPrefix(line, "- "), ": ")
			if !strings.HasPrefix(line, "- ") || !ok || label == "없는 것" {
				continue
			}
			prefix := workflowPrefix
			if label == "OperatorService" {
				prefix = operatorPrefix
			}
			for _, name := range strings.Split(names, ", ") {
				name = strings.Trim(name, "`")
				if !strings.HasPrefix(name, "/") {
					name = prefix + name
				}
				set[name] = struct{}{}
			}
		}
		got[title] = set
	}
	got["admin"] = union(got["admin"], got["operator"])
	for title, want := range map[string]apiSet{
		"공통": commonAPIs, "dispatcher": dispatcherAPIs, "worker": workerAPIs, "operator": operatorAPIs, "admin": adminAPIs,
	} {
		for _, api := range slices.Sorted(maps.Keys(union(got[title], want))) {
			if !want.has(api) {
				t.Errorf("%s: 문서에만 있음 %s", title, api)
			}
			if !got[title].has(api) {
				t.Errorf("%s: 코드에만 있음 %s", title, api)
			}
		}
	}
}
