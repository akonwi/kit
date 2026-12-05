-- A plain message uses the child task queue, but creates no request or completion delivery.
ALTER TABLE subagent_tasks ADD COLUMN post_details BLOB;
