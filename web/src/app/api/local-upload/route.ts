// Local stand-in for presigned R2 uploads; 404 whenever R2 credentials exist.
import { handleLocalUpload } from "@/lib/media/local-upload";
import { runtimeForRequest } from "@/lib/runtime";

export const dynamic = "force-dynamic";

async function handle(request: Request): Promise<Response> {
  return handleLocalUpload(request, await runtimeForRequest(request));
}

export { handle as PUT, handle as GET, handle as POST };
