# Project example

This fictional project processed image thumbnails asynchronously. The job API stored a client-generated idempotency key and returned the existing job when it received a duplicate request.

## Backpressure and recovery

A bounded queue protected the worker pool. Workers returned failed jobs to the queue with capped exponential backoff. A separate reconciliation job detected jobs that had been abandoned after a worker crash.
