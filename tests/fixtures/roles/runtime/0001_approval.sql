-- bot-approval 저장소 마이그레이션이 만드는 표의 모양. 권한과 관계없는 제약은 뺌
CREATE TABLE approval_proposals (
    id text PRIMARY KEY,
    expires_at bigint NOT NULL,
    required int NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    rejected_by text,
    rejected_at timestamptz,
    claimed_at timestamptz,
    finished_at timestamptz,
    run_err text,
    card_sha256 text NOT NULL,
    content_sha256 text NOT NULL
);
CREATE TABLE approval_approvers (
    proposal_id text NOT NULL REFERENCES approval_proposals (id),
    approver text NOT NULL,
    approved_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (proposal_id, approver)
);
-- 실수로 넓게 준 권한. sql/roles가 거둬야 함
GRANT ALL ON approval_proposals, approval_approvers TO bot_approval, bot_runtime;
