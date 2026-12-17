// Settings, read once at start-up.
export const SESSION_SECRET = process.env.SESSION_SECRET || 'potluck-dev-secret';
export const PORT = Number(process.env.PORT) || 3000;
