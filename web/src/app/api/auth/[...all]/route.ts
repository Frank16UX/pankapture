// Owner sign-in (Better Auth). Sign-up is disabled; the owner account comes
// from `pnpm owner:create`.
import { runtimeForRequest } from "@/lib/runtime";

export const dynamic = "force-dynamic";

async function handle(request: Request): Promise<Response> {
  const deps = await runtimeForRequest(request);
  return deps.auth.handler(request);
}

export { handle as GET, handle as POST };
