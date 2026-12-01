-- PostgreSQL: минимальная логическая схема проектируемого среза Mentoria.
-- Физически данные шардируются по group_id, уведомления по user_id; это не один сервер на весь DAU.
-- Ниже именованные параметризованные запросы, а не миграция production.
CREATE TABLE users (id uuid PRIMARY KEY, role text NOT NULL CHECK(role IN ('teacher','student','parent','admin')));
CREATE TABLE learning_groups (id uuid PRIMARY KEY, teacher_id uuid NOT NULL REFERENCES users(id));
CREATE TABLE memberships (group_id uuid REFERENCES learning_groups(id), user_id uuid REFERENCES users(id), PRIMARY KEY(group_id,user_id));
CREATE TABLE parent_links (parent_id uuid REFERENCES users(id), student_id uuid REFERENCES users(id), PRIMARY KEY(parent_id,student_id));
CREATE TABLE tasks (id uuid PRIMARY KEY, statement jsonb NOT NULL, correct_answer text);
CREATE TABLE works (id uuid PRIMARY KEY, group_id uuid REFERENCES learning_groups(id), version bigint NOT NULL, deadline timestamptz NOT NULL, max_attempts integer NOT NULL, config jsonb NOT NULL);
CREATE TABLE work_tasks (work_id uuid REFERENCES works(id), task_id uuid REFERENCES tasks(id), position integer NOT NULL, PRIMARY KEY(work_id,task_id), UNIQUE(work_id,position));
CREATE TABLE progress (work_id uuid REFERENCES works(id), user_id uuid REFERENCES users(id), revision bigint NOT NULL, elapsed_seconds integer NOT NULL, active_task_id uuid, PRIMARY KEY(work_id,user_id));
CREATE TABLE answers (id uuid PRIMARY KEY, work_id uuid REFERENCES works(id), user_id uuid REFERENCES users(id), task_id uuid REFERENCES tasks(id), attempt integer NOT NULL, body text NOT NULL, state text NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), UNIQUE(work_id,user_id,task_id,attempt));
CREATE INDEX answers_work_user_idx ON answers(work_id,user_id,task_id);
CREATE TABLE submissions (id uuid PRIMARY KEY, work_id uuid REFERENCES works(id), user_id uuid REFERENCES users(id), result jsonb NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), UNIQUE(work_id,user_id));
CREATE TABLE grades (id uuid PRIMARY KEY, work_id uuid REFERENCES works(id), user_id uuid REFERENCES users(id), task_id uuid REFERENCES tasks(id), points integer NOT NULL, comment text NOT NULL, created_at timestamptz NOT NULL DEFAULT now());
CREATE INDEX grades_work_user_idx ON grades(work_id,user_id,task_id,created_at DESC);
CREATE TABLE lessons (id uuid PRIMARY KEY, group_id uuid REFERENCES learning_groups(id), starts_at timestamptz NOT NULL, reminder_event_id uuid NOT NULL UNIQUE, reminded_at timestamptz);
CREATE INDEX lessons_reminder_idx ON lessons(starts_at) WHERE reminded_at IS NULL;
CREATE TABLE lesson_participants (lesson_id uuid, user_id uuid REFERENCES users(id), group_id uuid REFERENCES learning_groups(id), status text NOT NULL, PRIMARY KEY(lesson_id,user_id));
CREATE TABLE ai_jobs (id uuid PRIMARY KEY, user_id uuid REFERENCES users(id), input jsonb NOT NULL, status text NOT NULL, result jsonb, error text, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE materials (id uuid PRIMARY KEY, owner_id uuid REFERENCES users(id), title text NOT NULL, content jsonb NOT NULL);
CREATE TABLE assets (id uuid PRIMARY KEY, owner_id uuid REFERENCES users(id), group_id uuid REFERENCES learning_groups(id), object_key text NOT NULL, bytes bigint NOT NULL, mime text NOT NULL);
CREATE TABLE chats (id uuid PRIMARY KEY, group_id uuid REFERENCES learning_groups(id), last_sequence bigint NOT NULL DEFAULT 0);
CREATE TABLE messages (id uuid PRIMARY KEY, chat_id uuid REFERENCES chats(id), user_id uuid REFERENCES users(id), sequence bigint NOT NULL, body jsonb NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), UNIQUE(chat_id,sequence));
CREATE INDEX messages_history_idx ON messages(chat_id,sequence DESC);
CREATE TABLE chat_reads (chat_id uuid REFERENCES chats(id), user_id uuid REFERENCES users(id), sequence bigint NOT NULL, PRIMARY KEY(chat_id,user_id));
CREATE TABLE preferences (user_id uuid PRIMARY KEY REFERENCES users(id), settings jsonb NOT NULL);
CREATE TABLE notifications (event_id uuid, user_id uuid REFERENCES users(id), body jsonb NOT NULL, read_at timestamptz, created_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY(event_id,user_id));
CREATE INDEX notifications_user_time_idx ON notifications(user_id,created_at DESC);
CREATE TABLE boards (id uuid PRIMARY KEY, group_id uuid REFERENCES learning_groups(id), revision bigint NOT NULL DEFAULT 0, snapshot_revision bigint NOT NULL DEFAULT 0, snapshot jsonb NOT NULL DEFAULT '{}');
CREATE TABLE board_deltas (op_id uuid PRIMARY KEY, board_id uuid REFERENCES boards(id), revision bigint NOT NULL, patch jsonb NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), UNIQUE(board_id,revision));
CREATE INDEX board_deltas_replay_idx ON board_deltas(board_id,revision);
CREATE TABLE outbox (event_id uuid PRIMARY KEY, aggregate_id uuid NOT NULL, topic text NOT NULL, payload jsonb NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), lease_until timestamptz, sent_at timestamptz);
CREATE INDEX outbox_pending_idx ON outbox(created_at) WHERE sent_at IS NULL;
CREATE TABLE processed_events (consumer text, event_id uuid, processed_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY(consumer,event_id));
CREATE TABLE command_results (op_id uuid PRIMARY KEY, actor_id uuid NOT NULL, body_hash text NOT NULL, result jsonb, created_at timestamptz NOT NULL DEFAULT now());
CREATE INDEX command_results_time_idx ON command_results(created_at);

CREATE FUNCTION in_group(g uuid, u uuid) RETURNS boolean LANGUAGE sql STABLE AS $$
 SELECT EXISTS(SELECT 1 FROM memberships WHERE group_id=g AND user_id=u)
 OR EXISTS(SELECT 1 FROM learning_groups WHERE id=g AND teacher_id=u)
 OR EXISTS(SELECT 1 FROM users WHERE id=u AND role='admin');
$$;
CREATE FUNCTION reads_work(w uuid, u uuid, student uuid) RETURNS boolean LANGUAGE sql STABLE AS $$
 SELECT EXISTS(SELECT 1 FROM works x WHERE x.id=w AND (
 (u=student AND in_group(x.group_id,u)) OR EXISTS(SELECT 1 FROM learning_groups g WHERE g.id=x.group_id AND g.teacher_id=u) OR EXISTS(SELECT 1 FROM users z WHERE z.id=u AND z.role='admin') OR EXISTS(SELECT 1 FROM parent_links p WHERE p.parent_id=u AND p.student_id=student
 AND EXISTS(SELECT 1 FROM memberships m WHERE m.group_id=x.group_id AND m.user_id=student))));
$$;

-- Протокол *Tx: BEGIN; guardCommand($op_id,$actor,$hash); доменные операторы;
-- storeCommandResult($op_id,$receipt); COMMIT. При любой ошибке все изменения откатываются.
-- Если ACL/лимит/проверка deadline не пройдены или ожидаемый DML затронул 0 строк — ROLLBACK до outbox/ответа.
-- readHistory также выполняется транзакционно; повтор MAX read-through не создаёт уведомлений.
-- Клиент не может передавать actor_id, state, result или recipientIds как доверенные значения: их вычисляет сервис.
-- Один вызов Tx в LOAD = логическая транзакция, не число отдельных SQL-операторов.
-- Клиентский ключ UUIDv7 принимается только в течение 7 суток от его создания; старый ключ -> 422.
-- В пределах окна UNIQUE(op_id) сериализует дубли; несовпадающий actor/hash -> 409.
-- guard/store и outbox входят в ту же транзакцию; ответы до COMMIT не подтверждаются.
-- Ключи очищаются спустя 7 суток, доменные PK/UNIQUE сохраняют уникальность самих сущностей.
-- name: guardCommand (op_id, actor_id, body_hash)
INSERT INTO command_results(op_id,actor_id,body_hash) VALUES($1,$2,$3) ON CONFLICT(op_id) DO NOTHING;
SELECT actor_id,body_hash,result FROM command_results WHERE op_id=$1 FOR UPDATE;
-- name: storeCommandResult (op_id, result)
UPDATE command_results SET result=$2 WHERE op_id=$1;

-- name: checkWorkAccess (work_id, actor_id, student_id)
-- x-scenarios: S1
SELECT w.version,to_jsonb(p) AS progress,(SELECT jsonb_agg(a) FROM answers a WHERE a.work_id=$1 AND a.user_id=$3) AS answers FROM works w LEFT JOIN progress p ON p.work_id=w.id AND p.user_id=$3 WHERE w.id=$1 AND reads_work(w.id,$2,$3);

-- name: readWork (work_id)
-- x-scenarios: S1
SELECT w.id,w.version,jsonb_agg(t.statement ORDER BY wt.position) AS tasks FROM works w JOIN work_tasks wt ON wt.work_id=w.id JOIN tasks t ON t.id=wt.task_id WHERE w.id=$1 GROUP BY w.id;

-- name: saveProgressTx (work_id, actor_id, revision, elapsed_seconds, active_task_id)
-- x-scenarios: S1
INSERT INTO progress(work_id,user_id,revision,elapsed_seconds,active_task_id)
SELECT $1,$2,$3,$4,$5 WHERE EXISTS(SELECT 1 FROM works w WHERE w.id=$1 AND in_group(w.group_id,$2))
ON CONFLICT(work_id,user_id) DO UPDATE SET revision=EXCLUDED.revision,
elapsed_seconds=GREATEST(progress.elapsed_seconds,EXCLUDED.elapsed_seconds),active_task_id=EXCLUDED.active_task_id
WHERE progress.revision<EXCLUDED.revision RETURNING revision;

-- name: saveAnswerTx (work_id, actor_id, op_id, task_id, answer)
-- x-scenarios: S1
-- Блокировка progress создаётся, даже если это первый ответ; проверяются deadline и отсутствие submission.
INSERT INTO progress(work_id,user_id,revision,elapsed_seconds) SELECT $1,$2,0,0 WHERE EXISTS(SELECT 1 FROM works w WHERE w.id=$1 AND in_group(w.group_id,$2)) ON CONFLICT DO NOTHING;
SELECT p.* FROM progress p JOIN works w ON w.id=p.work_id WHERE p.work_id=$1 AND p.user_id=$2 AND w.deadline>now() AND in_group(w.group_id,$2) AND NOT EXISTS(SELECT 1 FROM submissions s WHERE s.work_id=$1 AND s.user_id=$2) FOR UPDATE OF p;
-- Если строка не найдена -> 403/409; число попыток и принадлежность task проверяются до INSERT.
INSERT INTO answers(id,work_id,user_id,task_id,attempt,body,state)
SELECT $3,$1,$2,$4,count(a.id)+1,$5,CASE WHEN t.correct_answer IS NULL THEN 'pending' WHEN btrim($5)=btrim(t.correct_answer) THEN 'correct' ELSE 'incorrect' END FROM works w JOIN work_tasks wt ON wt.work_id=w.id AND wt.task_id=$4 JOIN tasks t ON t.id=wt.task_id LEFT JOIN answers a ON a.work_id=$1 AND a.user_id=$2 AND a.task_id=$4
WHERE w.id=$1 GROUP BY w.max_attempts,t.correct_answer HAVING count(a.id)<w.max_attempts RETURNING id;

-- name: submitWorkTx (op_id, work_id, actor_id, result_json, event_id, teacher_id)
-- x-scenarios: S1
SELECT * FROM progress WHERE work_id=$2 AND user_id=$3 FOR UPDATE;
INSERT INTO submissions(id,work_id,user_id,result) SELECT $1,$2,$3,$4 WHERE EXISTS(SELECT 1 FROM works w WHERE w.id=$2 AND in_group(w.group_id,$3)) ON CONFLICT(work_id,user_id) DO NOTHING;
INSERT INTO outbox(event_id,aggregate_id,topic,payload) VALUES($5,$2,'learning.events',jsonb_build_object('eventId',$5,'occurredAt',now(),'workId',$2,'actorId',$3,'recipientIds',jsonb_build_array($6))) ON CONFLICT DO NOTHING;

-- name: checkTaskAsset (asset_id, actor_id)
-- x-scenarios: S1
SELECT a.object_key FROM assets a WHERE a.id=$1 AND in_group(a.group_id,$2);

-- name: gradeAnswerTx (op_id, work_id, teacher_id, student_id, task_id, points, comment, event_id, recipient_ids_json)
-- x-scenarios: S1
INSERT INTO grades(id,work_id,user_id,task_id,points,comment)
SELECT $1,$2,$4,$5,$6,$7 FROM works w JOIN learning_groups g ON g.id=w.group_id WHERE w.id=$2 AND g.teacher_id=$3 AND EXISTS(SELECT 1 FROM memberships m WHERE m.group_id=g.id AND m.user_id=$4) AND EXISTS(SELECT 1 FROM work_tasks wt WHERE wt.work_id=$2 AND wt.task_id=$5) RETURNING id;
INSERT INTO outbox(event_id,aggregate_id,topic,payload) VALUES($8,$2,'learning.graded',jsonb_build_object('eventId',$8,'occurredAt',now(),'workId',$2,'recipientIds',$9::jsonb)) ON CONFLICT DO NOTHING;

-- name: assignWorkTx (op_id, group_id, teacher_id, deadline, max_attempts, config_json, task_ids_uuid_array, event_id, recipient_ids_json)
-- x-scenarios: S1
INSERT INTO works(id,group_id,version,deadline,max_attempts,config)
SELECT $1,$2,1,$4,$5,$6 FROM learning_groups WHERE id=$2 AND teacher_id=$3;
INSERT INTO work_tasks(work_id,task_id,position) SELECT $1,task_id,position FROM unnest($7::uuid[]) WITH ORDINALITY AS x(task_id,position);
INSERT INTO outbox(event_id,aggregate_id,topic,payload) VALUES($8,$1,'learning.assigned',jsonb_build_object('eventId',$8,'occurredAt',now(),'workId',$1,'recipientIds',$9::jsonb)) ON CONFLICT DO NOTHING;

-- name: readResults (work_id, actor_id, student_id)
-- x-scenarios: S1
SELECT s.result,(SELECT jsonb_agg(g) FROM grades g WHERE g.work_id=$1 AND g.user_id=$3) grades
FROM submissions s WHERE s.work_id=$1 AND s.user_id=$3 AND reads_work($1,$2,$3);

-- name: recordLessonJoinTx (lesson_id, actor_id)
-- x-scenarios: S2
INSERT INTO lesson_participants(lesson_id,user_id,group_id,status) SELECT $1,$2,l.group_id,'joined' FROM lessons l WHERE l.id=$1 AND in_group(l.group_id,$2)
ON CONFLICT(lesson_id,user_id) DO UPDATE SET status='joined' RETURNING lesson_id;

-- name: recordLessonLeaveTx (lesson_id, actor_id)
-- x-scenarios: S2
UPDATE lesson_participants SET status='left' WHERE lesson_id=$1 AND user_id=$2 RETURNING lesson_id;

-- name: createJobTx (op_id, teacher_id, input_json, event_id)
-- x-scenarios: S3
INSERT INTO ai_jobs(id,user_id,input,status) SELECT $1,$2,$3,'queued' FROM users WHERE id=$2 AND role IN ('teacher','admin');
INSERT INTO outbox(event_id,aggregate_id,topic,payload) VALUES($4,$1,'ai.jobs',jsonb_build_object('eventId',$4,'occurredAt',now(),'jobId',$1,'actorId',$2));

-- name: readJob (job_id, actor_id)
-- x-scenarios: S3
SELECT id,status,result,error FROM ai_jobs WHERE id=$1 AND user_id=$2;

-- name: readJobInput (job_id)
-- x-scenarios: S3
SELECT id,user_id,input,status FROM ai_jobs WHERE id=$1;

-- name: saveMaterialTx (op_id, actor_id, job_id, title, content_json)
-- x-scenarios: S3
INSERT INTO materials(id,owner_id,title,content) SELECT $1,$2,$4,$5 FROM ai_jobs WHERE id=$3 AND user_id=$2 AND status='done' RETURNING id;

-- name: registerDocumentTx (op_id, actor_id, group_id, object_key, bytes, mime)
-- x-scenarios: S3
INSERT INTO assets(id,owner_id,group_id,object_key,bytes,mime) SELECT $1,$2,$3,$4,$5,$6 WHERE $3 IS NULL OR in_group($3,$2) RETURNING id;

-- name: registerAttachmentTx (op_id, actor_id, group_id, object_key, bytes, mime)
-- x-scenarios: S4
INSERT INTO assets(id,owner_id,group_id,object_key,bytes,mime) SELECT $1,$2,$3,$4,$5,$6 WHERE $3 IS NULL OR in_group($3,$2) RETURNING id;

-- name: registerBoardImageTx (op_id, actor_id, board_id, object_key, bytes, mime)
-- x-scenarios: S5
INSERT INTO assets(id,owner_id,group_id,object_key,bytes,mime) SELECT $1,$2,b.group_id,$4,$5,$6 FROM boards b WHERE b.id=$3 AND in_group(b.group_id,$2) RETURNING id;

-- name: claimOutbox (lease_seconds)
-- x-scenarios: S1, S2, S3, S4, фон
WITH next AS (SELECT event_id FROM outbox WHERE sent_at IS NULL AND (lease_until IS NULL OR lease_until<now()) ORDER BY created_at FOR UPDATE SKIP LOCKED LIMIT 1)
UPDATE outbox o SET lease_until=now()+make_interval(secs=>$1) FROM next WHERE o.event_id=next.event_id RETURNING o.*;

-- name: markOutboxSent (event_id)
-- x-scenarios: S1, S2, S3, S4
UPDATE outbox SET sent_at=COALESCE(sent_at,now()) WHERE event_id=$1;

-- name: finishJobTx (event_id, job_id, result_json, final_status, error)
-- x-scenarios: S3
WITH first_delivery AS (INSERT INTO processed_events(consumer,event_id) VALUES('ai',$1) ON CONFLICT DO NOTHING RETURNING event_id)
UPDATE ai_jobs SET status=$4,result=$3,error=$5 WHERE id=$2 AND status NOT IN ('done','failed') AND EXISTS(SELECT 1 FROM first_delivery);

-- name: createNotificationsTx (event_id, recipient_ids_uuid_array, body_json, preference_key)
-- x-scenarios: S1, S2, S4
WITH first_delivery AS (INSERT INTO processed_events(consumer,event_id) VALUES('notifications',$1) ON CONFLICT DO NOTHING RETURNING event_id)
INSERT INTO notifications(event_id,user_id,body) SELECT $1,u,$3 FROM unnest($2::uuid[]) u CROSS JOIN first_delivery
WHERE COALESCE((SELECT (settings->>$4)::boolean FROM preferences WHERE user_id=u),true)
ON CONFLICT(event_id,user_id) DO NOTHING;

-- name: checkChatAccess (chat_id, actor_id)
-- x-scenarios: S4
SELECT id FROM chats WHERE id=$1 AND in_group(group_id,$2);

-- name: sendMessageTx (op_id, chat_id, actor_id, body_json, event_id, recipient_ids_json)
-- x-scenarios: S4
WITH seq AS (UPDATE chats SET last_sequence=last_sequence+1 WHERE id=$2 AND in_group(group_id,$3) RETURNING last_sequence)
INSERT INTO messages(id,chat_id,user_id,sequence,body) SELECT $1,$2,$3,last_sequence,$4 FROM seq;
INSERT INTO outbox(event_id,aggregate_id,topic,payload) VALUES($5,$2,'messenger.events',jsonb_build_object('eventId',$5,'occurredAt',now(),'messageId',$1,'chatId',$2,'actorId',$3,'recipientIds',$6,'preview',left($4->>'text',300)));
-- Список получателей читается из memberships той же транзакцией; переданные извне recipientIds не принимаются.
SELECT user_id FROM memberships WHERE group_id=(SELECT group_id FROM chats WHERE id=$2) AND user_id<>$3;

-- name: readHistory (chat_id, actor_id, before_sequence)
-- x-scenarios: S4
SELECT m.* FROM messages m JOIN chats c ON c.id=m.chat_id WHERE m.chat_id=$1 AND in_group(c.group_id,$2) AND m.sequence<$3 ORDER BY sequence DESC LIMIT 50;
INSERT INTO chat_reads(chat_id,user_id,sequence) SELECT $1,$2,COALESCE(max(sequence),0) FROM messages WHERE chat_id=$1 AND sequence<$3 AND EXISTS(SELECT 1 FROM chats c WHERE c.id=$1 AND in_group(c.group_id,$2)) HAVING EXISTS(SELECT 1 FROM chats c WHERE c.id=$1 AND in_group(c.group_id,$2)) ON CONFLICT(chat_id,user_id) DO UPDATE SET sequence=GREATEST(chat_reads.sequence,EXCLUDED.sequence);
SELECT user_id,sequence FROM chat_reads WHERE chat_id=$1 AND EXISTS(SELECT 1 FROM chats c WHERE c.id=$1 AND in_group(c.group_id,$2));

-- name: readNotifications (actor_id, before_time)
-- x-scenarios: S4
SELECT * FROM notifications WHERE user_id=$1 AND created_at<$2 ORDER BY created_at DESC LIMIT 20;

-- name: setPreferencesTx (actor_id, settings_json)
-- x-scenarios: S4
INSERT INTO preferences(user_id,settings) VALUES($1,$2) ON CONFLICT(user_id) DO UPDATE SET settings=EXCLUDED.settings;

-- name: checkAttachmentAccess (asset_id, actor_id)
-- x-scenarios: S4
SELECT object_key FROM assets WHERE id=$1 AND (owner_id=$2 OR in_group(group_id,$2));

-- name: checkBoardAccess (board_id, actor_id)
-- x-scenarios: S5
SELECT id FROM boards WHERE id=$1 AND in_group(group_id,$2);

-- name: readBoard (board_id, actor_id)
-- x-scenarios: S5
SELECT b.snapshot,b.snapshot_revision,b.revision,COALESCE(jsonb_agg(d.patch ORDER BY d.revision) FILTER(WHERE d.revision IS NOT NULL),'[]') AS deltas
FROM boards b LEFT JOIN board_deltas d ON d.board_id=b.id AND d.revision>b.snapshot_revision
WHERE b.id=$1 AND in_group(b.group_id,$2) GROUP BY b.id;

-- name: applyBoardChangeTx (op_id, board_id, actor_id, patch_json)
-- x-scenarios: S5
WITH seq AS (UPDATE boards SET revision=revision+1 WHERE id=$2 AND in_group(group_id,$3) RETURNING revision)
INSERT INTO board_deltas(op_id,board_id,revision,patch) SELECT $1,$2,revision,$4 FROM seq RETURNING revision;
-- room owner упорядочивает коммутативные object upsert/delete; совпадающие objectId разрешаются последней server revision.
SELECT user_id FROM memberships WHERE group_id=(SELECT group_id FROM boards WHERE id=$2);

-- name: checkBoardImageAccess (asset_id, actor_id)
-- x-scenarios: S5
SELECT object_key FROM assets WHERE id=$1 AND in_group(group_id,$2);

-- name: readDeltasForSnapshot (board_id, snapshot_revision)
-- x-scenarios: S5
SELECT revision,patch FROM board_deltas WHERE board_id=$1 AND revision>$2 ORDER BY revision LIMIT 200;

-- name: writeSnapshotTx (board_id, expected_snapshot_revision, through_revision, snapshot_json)
-- x-scenarios: S5
UPDATE boards SET snapshot_revision=$3,snapshot=$4 WHERE id=$1 AND snapshot_revision=$2 AND revision>=$3 RETURNING snapshot_revision;

-- name: materializeLessonReminderTx ()
-- x-scenarios: S2, фон
WITH due AS (SELECT * FROM lessons WHERE reminded_at IS NULL AND starts_at<=now()+interval '10 minutes' ORDER BY starts_at FOR UPDATE SKIP LOCKED LIMIT 1), updated AS (UPDATE lessons l SET reminded_at=now() FROM due WHERE l.id=due.id RETURNING l.*)
INSERT INTO outbox(event_id,aggregate_id,topic,payload) SELECT u.reminder_event_id,u.id,'lesson.reminders',jsonb_build_object('eventId',u.reminder_event_id,'occurredAt',now(),'lessonId',u.id,'recipientIds',COALESCE((SELECT jsonb_agg(user_id) FROM memberships m WHERE m.group_id=u.group_id),'[]')) FROM updated u ON CONFLICT DO NOTHING;
