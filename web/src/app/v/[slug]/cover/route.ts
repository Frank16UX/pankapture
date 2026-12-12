// The cover image: the poster before play and the link-preview image.
import { handleCover } from "@/lib/watch";
import { runtimeForRequest } from "@/lib/runtime";

export const dynamic = "force-dynamic";

type Context = { params: Promise<{ slug: string }> };

async function handle(request: Request, context: Context): Promise<Response> {
  const { slug } = await context.params;
  return handleCover(request, await runtimeForRequest(request), slug);
}

export { handle as GET, handle as HEAD };
