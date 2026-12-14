import { useEffect, useState } from "react";
import { AlertTriangle, CheckCircle2, Gift, Loader2 } from "lucide-react";
import { ensureAnonymousAuth } from "./lib/supabase";

type AuthState =
  | { status: "loading" }
  | { status: "ready"; userId: string }
  | { status: "error"; message: string };

// Phase 1 shell: checks the Supabase connection and the anonymous session.
// Onboarding, lobby and tabs arrive in later phases.
export default function App() {
  const [auth, setAuth] = useState<AuthState>({ status: "loading" });

  useEffect(() => {
    ensureAnonymousAuth()
      .then((session) => setAuth({ status: "ready", userId: session.user.id }))
      .catch((err: unknown) =>
        setAuth({ status: "error", message: err instanceof Error ? err.message : String(err) }),
      );
  }, []);

  return (
    <div className="pt-safe pb-safe pl-safe pr-safe min-h-full">
      <main className="mx-auto flex min-h-full max-w-md flex-col gap-6 px-4 py-8">
        <header className="flex items-center gap-3">
          <div className="flex size-11 items-center justify-center rounded-2xl border border-zinc-800 bg-zinc-900">
            <Gift className="size-6 text-emerald-500" aria-hidden />
          </div>
          <div>
            <h1 className="text-xl font-semibold tracking-tight">SantaPool</h1>
            <p className="text-sm text-zinc-400">Secret Santa et cagnottes partagées</p>
          </div>
        </header>

        <section className="rounded-2xl border border-zinc-800 bg-zinc-900 p-4">
          {auth.status === "loading" && (
            <p className="flex items-center gap-2 text-sm text-zinc-400">
              <Loader2 className="size-4 animate-spin" aria-hidden />
              Connexion…
            </p>
          )}
          {auth.status === "ready" && (
            <p className="flex items-center gap-2 text-sm text-emerald-500">
              <CheckCircle2 className="size-4" aria-hidden />
              Session anonyme active ·{" "}
              <span className="font-mono tabular-nums">{auth.userId.slice(0, 8)}</span>
            </p>
          )}
          {auth.status === "error" && (
            <p className="flex items-start gap-2 text-sm text-amber-500">
              <AlertTriangle className="mt-0.5 size-4 shrink-0" aria-hidden />
              {auth.message}
            </p>
          )}
        </section>
      </main>
    </div>
  );
}
