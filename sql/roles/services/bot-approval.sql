-- bot-approval 표의 권한. 열 목록의 근거는 bot-approval 저장소의 docs/design/gate-service.md 「서비스 역할 권한」
-- 먼저 모두 거둬 앞 배포가 준 권한이 남지 않게 함
REVOKE ALL ON approval_proposals, approval_approvers FROM bot_approval, bot_runtime;
GRANT SELECT, INSERT ON approval_proposals, approval_approvers TO bot_approval;
GRANT UPDATE (rejected_by, rejected_at, claimed_at, finished_at, run_err) ON approval_proposals TO bot_approval;
