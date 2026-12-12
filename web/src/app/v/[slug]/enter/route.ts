// /v/<slug>?k=<token> is rewritten here by the middleware: it remembers the
// invite in a session cookie and redirects to the clean address.
import { handleEnter } from "@/lib/watch";
import { runtimeForRequest } from "@/lib/runtime";

export const dynamic = "force-dynamic";

export async function GET(request: Request, context: { params: Promise<{ slug: string }> }): Promise<Response> {
  const { slug } = await context.params;
  return handleEnter(request, await runtimeForRequest(request), slug);
}
