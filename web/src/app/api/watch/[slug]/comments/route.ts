// Comments on the watch page.
import { handleCommentsGet, handleCommentsPost } from "@/lib/watch";
import { runtimeForRequest } from "@/lib/runtime";

export const dynamic = "force-dynamic";

type Context = { params: Promise<{ slug: string }> };

export async function GET(request: Request, context: Context): Promise<Response> {
  const { slug } = await context.params;
  return handleCommentsGet(request, await runtimeForRequest(request), slug);
}

export async function POST(request: Request, context: Context): Promise<Response> {
  const { slug } = await context.params;
  return handleCommentsPost(request, await runtimeForRequest(request), slug);
}
