-- 실패한 문장에 든 비밀번호가 서버 로그에 남지 않게 함
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
SET log_min_duration_statement = -1;
-- 동기 대기가 없어도 배포가 멈추지 않게 함. 다음 배포가 다시 맞춤
SET synchronous_commit = 'local';
-- 이미 준 멤버십의 알림을 숨김
SET client_min_messages = 'warning';
