import { get } from "./api";

const githubPackage = "com.suyiiyii.alldayrec";
export const releases = "https://github.com/suyiiyii/alldayrec/releases";

type Apk = { versionCode: number; package?: string };

// An older server may ignore the parameter. Only a manifest with the new ID requires a reinstall.
export async function hostedApk() {
  const path = "/api/app/latest";
  const apk = await get<Apk>(path, { package: githubPackage })
    .catch(() => get<Apk>(path))
    .catch(() => null);
  return { version: apk?.versionCode ?? 0, changedPackage: apk?.package === githubPackage };
}
