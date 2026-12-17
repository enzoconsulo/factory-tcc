import type { ActivityEvent } from "./types";

// Starter: the feed is not written yet.
export function ActivityFeed() {
  const events: ActivityEvent[] = [];
  return <p>{events.length} events</p>;
}
