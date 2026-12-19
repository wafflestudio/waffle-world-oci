-- 대시보드가 조회하는 계약 view. 컬럼 이름과 의미는 snutt v2 MySQL 스키마를 따른다.
-- 원본은 snutt_raw_v2(v2 MySQL 적재본)이다. 전환 전 v1 원본은 snutt_raw_v1에 그대로 남아 있다.
-- id는 STRING으로 둔다. v1 때 ObjectId(hex)를 담던 컬럼이라 타입을 바꾸면 이 view를 쓰는 쿼리가 깨질 수 있다.

CREATE SCHEMA IF NOT EXISTS `snutt-792f1.snutt` OPTIONS (location = 'US');

CREATE OR REPLACE VIEW `snutt-792f1.snutt.user` AS
SELECT
  CAST(id AS STRING) AS id,
  nickname,
  nickname_tag,
  is_email_verified,
  active,
  is_admin,
  has_local_login,
  has_apple_login,
  has_google_login,
  has_kakao_login,
  has_facebook_login,
  last_login_at,
  notification_checked_at,
  created_at
FROM `snutt-792f1.snutt_raw_v2.user`;

-- 이관된 시간표의 created_at은 v1 ObjectId에 담긴 생성 시각이다.
CREATE OR REPLACE VIEW `snutt-792f1.snutt.timetable` AS
SELECT
  CAST(id AS STRING) AS id,
  CAST(user_id AS STRING) AS user_id,
  year,
  semester,
  title,
  is_primary,
  created_at,
  updated_at
FROM `snutt-792f1.snutt_raw_v2.timetable`;

-- lecture_id가 NULL이면 사용자가 직접 만든 강의다. 강의명·학점은 사용자가 바꾼 값이 있으면 그 값을 쓴다.
-- 이관된 강의 항목의 created_at은 시간표의 updated_at으로 채워져 있어 추가 시각으로 쓸 수 없다.
-- 그래서 v1 때처럼 idv1(ObjectId)의 앞 4바이트(생성 시각, 초)를 쓴다. v2에서 추가한 항목도 추가할 때 만든 ObjectId라 같다.
-- v1에서 시간표를 복사하면 항목 idv1은 원본 것을 유지했으므로 시간표 생성 시각보다 이르면 시간표 생성 시각을 쓴다.
-- timetable과 timetable_lecture는 따로 읽으므로 그 사이에 생긴 시간표가 없을 수 있다. 그래서 LEFT JOIN으로 항목을 남긴다.
CREATE OR REPLACE VIEW `snutt-792f1.snutt.timetable_lecture` AS
SELECT
  CAST(tl.id AS STRING) AS id,
  CAST(tl.timetable_id AS STRING) AS timetable_id,
  CAST(tl.lecture_id AS STRING) AS lecture_id,
  COALESCE(tl.override_course_title, l.course_title) AS course_title,
  COALESCE(tl.override_credit, l.credit) AS credit,
  GREATEST(
    COALESCE(TIMESTAMP_SECONDS(SAFE_CAST(CONCAT('0x', SUBSTR(tl.idv1, 1, 8)) AS INT64)), tl.created_at),
    COALESCE(t.created_at, tl.created_at)
  ) AS created_at
FROM `snutt-792f1.snutt_raw_v2.timetable_lecture` AS tl
LEFT JOIN `snutt-792f1.snutt_raw_v2.timetable` AS t ON t.id = tl.timetable_id
LEFT JOIN `snutt-792f1.snutt_raw_v2.lecture` AS l ON l.id = tl.lecture_id;

-- 강의평. course는 과목번호+교수 단위다.
CREATE OR REPLACE VIEW `snutt-792f1.snutt.course` AS
SELECT
  CAST(id AS STRING) AS id,
  course_number,
  instructor,
  title,
  created_at
FROM `snutt-792f1.snutt_raw_v2.course`;

-- 본문은 글자 수(content_length)만 있다. 작성자 사용자 행이 지워지면 user_id가 NULL이다.
CREATE OR REPLACE VIEW `snutt-792f1.snutt.evaluation` AS
SELECT
  CAST(id AS STRING) AS id,
  CAST(course_id AS STRING) AS course_id,
  CAST(user_id AS STRING) AS user_id,
  year,
  semester,
  content_length,
  grade_satisfaction,
  teaching_skill,
  gains,
  life_balance,
  rating,
  like_count,
  is_hidden,
  is_reported,
  from_snuev,
  created_at,
  updated_at
FROM `snutt-792f1.snutt_raw_v2.evaluation`;

CREATE OR REPLACE VIEW `snutt-792f1.snutt.evaluation_like` AS
SELECT
  CAST(id AS STRING) AS id,
  CAST(evaluation_id AS STRING) AS evaluation_id,
  CAST(user_id AS STRING) AS user_id,
  created_at
FROM `snutt-792f1.snutt_raw_v2.evaluation_like`;

-- 친구 관계. is_accepted가 FALSE면 아직 수락하지 않은 요청이다.
-- 거절하거나 끊은 관계는 원본에서 지워지므로 여기에도 없다.
CREATE OR REPLACE VIEW `snutt-792f1.snutt.friend` AS
SELECT
  CAST(id AS STRING) AS id,
  CAST(from_user_id AS STRING) AS from_user_id,
  CAST(to_user_id AS STRING) AS to_user_id,
  is_accepted,
  created_at,
  updated_at
FROM `snutt-792f1.snutt_raw_v2.friend`;
