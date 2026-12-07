-- pingwing - the free and open Lisp-powered notification nexus
--
-- SPDX-License-Identifier: MIT
-- Copyright © Josep Bigorra <jjbigorra@gmail.com>

-- Record the trace a task was queued under.
--
-- A caller that reached pingwing over HTTP already has an id for its own
-- request, and the delivery that request asked for happens minutes later and on
-- another thread.  This is the column that joins them: the W3C `traceparent' of
-- the request is stored with the task, and the worker opens its span below it,
-- so the line that queued the task and the lines of its delivery carry one
-- trace id and a reader who has either finds both.
--
-- Empty for a task queued by something that is not an HTTP request, or queued
-- before this column existed: those deliveries are named by their task id alone.

ALTER TABLE tasks ADD COLUMN traceparent TEXT;
