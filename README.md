# 포커룰루 팀전 자리 맵

현장 테이블별로 배치된 팀의 온라인 등록 인원을 보여 주는 화면.

- 스태프 화면: 주소를 열면 바로 보인다. 읽기 전용.
- 세팅 화면: 주소 뒤에 `?admin` 을 붙이고 관리자 키를 넣는다.
- 배치 데이터: Supabase `project-dashboard` 프로젝트의 `team_seatmap` 표 (`schema.sql`).
- 등록 인원: 중계 화면과 같은 관전 서버에서 10초마다 읽는다.

`index.html` 은 `index.template.html` 에 공개 키를 넣어 만든 파일이다.
