import { createClient, type Session, type SupportedStorage } from "@supabase/supabase-js";
import { Preferences } from "@capacitor/preferences";

const url = import.meta.env.VITE_SUPABASE_URL;
const key = import.meta.env.VITE_SUPABASE_PUBLISHABLE_KEY;

export const isSupabaseConfigured = Boolean(url && key);

// The anonymous session is the user's only identity. WKWebView localStorage can be evicted by iOS,
// whereas Preferences (UserDefaults / SharedPreferences) survives app restarts and updates.
const preferencesStorage: SupportedStorage = {
  getItem: async (k) => (await Preferences.get({ key: k })).value,
  setItem: async (k, v) => {
    await Preferences.set({ key: k, value: v });
  },
  removeItem: async (k) => {
    await Preferences.remove({ key: k });
  },
};

export const supabase = createClient(
  url || "http://localhost:54321",
  key || "missing-supabase-key",
  {
    auth: {
      storage: preferencesStorage,
      persistSession: true,
      autoRefreshToken: true,
      detectSessionInUrl: false,
    },
  },
);

let pending: Promise<Session> | null = null;

/**
 * Returns the current session, signing in anonymously only when no session is stored.
 * Concurrent callers share one sign-in. A failed session read throws instead of creating a new
 * anonymous user, because a new user would silently lose every event membership.
 */
export function ensureAnonymousAuth(): Promise<Session> {
  if (!isSupabaseConfigured) {
    return Promise.reject(
      new Error("Supabase n'est pas configuré : renseignez VITE_SUPABASE_URL et VITE_SUPABASE_PUBLISHABLE_KEY."),
    );
  }

  pending ??= (async () => {
    const { data, error } = await supabase.auth.getSession();
    if (error) throw error;
    if (data.session) return data.session;

    const signIn = await supabase.auth.signInAnonymously();
    if (signIn.error) throw signIn.error;
    if (!signIn.data.session) throw new Error("La connexion anonyme n'a pas renvoyé de session.");
    return signIn.data.session;
  })().catch((err: unknown) => {
    pending = null;
    throw err;
  });

  return pending;
}
