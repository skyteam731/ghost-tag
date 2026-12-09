CREATE TABLE IF NOT EXISTS rooms (
	code text PRIMARY KEY,
	state jsonb NOT NULL,
	deadline timestamptz
);
CREATE INDEX IF NOT EXISTS rooms_deadline_idx ON rooms(deadline) WHERE deadline IS NOT NULL;

CREATE TABLE IF NOT EXISTS room_tokens (
	room_code text NOT NULL REFERENCES rooms(code) ON DELETE CASCADE,
	digest bytea NOT NULL,
	player_id text NOT NULL,
	PRIMARY KEY (room_code,digest),
	UNIQUE (room_code,player_id)
);

CREATE TABLE IF NOT EXISTS task_evidence (
	room_code text NOT NULL REFERENCES rooms(code) ON DELETE CASCADE,
	id text NOT NULL,
	player_id text NOT NULL,
	answer text NOT NULL,
	photo bytea,
	PRIMARY KEY (room_code,id),
	FOREIGN KEY (room_code,player_id) REFERENCES room_tokens(room_code,player_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS task_evidence_player_idx ON task_evidence(room_code,player_id);

CREATE TABLE IF NOT EXISTS idempotency (
	scope text NOT NULL,
	actor text NOT NULL,
	request_id uuid NOT NULL,
	fingerprint bytea NOT NULL,
	response jsonb NOT NULL,
	PRIMARY KEY (scope,actor,request_id)
);

CREATE TABLE IF NOT EXISTS room_media (
	room_code text NOT NULL REFERENCES rooms(code) ON DELETE CASCADE,
	id text NOT NULL,
	kind text NOT NULL,
	name text NOT NULL,
	content_type text NOT NULL,
	size bigint NOT NULL DEFAULT 0,
	announced boolean NOT NULL DEFAULT false,
	created_at timestamptz NOT NULL DEFAULT now(),
	PRIMARY KEY (room_code,id)
);

CREATE TABLE IF NOT EXISTS room_media_chunks (
	room_code text NOT NULL,
	id text NOT NULL,
	part integer NOT NULL,
	data bytea NOT NULL,
	PRIMARY KEY (room_code,id,part),
	FOREIGN KEY (room_code,id) REFERENCES room_media(room_code,id) ON DELETE CASCADE
);
