export type EventKind = "comment" | "deploy" | "alert";

export type ActivityEvent = {
  id: string;
  actor: string;
  kind: EventKind;
  title: string;
  details: string;
  at: string; // ISO 8601
  url?: string; // the related ticket, as sent by the integrations
};
