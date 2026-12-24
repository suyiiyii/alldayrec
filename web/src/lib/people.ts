import { inApp } from "./app";

export const personPage = (person: string) => ({ path: "/speakers", query: { person } });

// The app hands only the path to the People tab. Keep the name in that path until the tab opens.
export const personLink = (name: string) =>
  inApp ? `/p/${encodeURIComponent(name)}` : personPage(name);
