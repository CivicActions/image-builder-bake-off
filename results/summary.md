# Bake-off results

Pipelines: 99741, 99742, 99746, 99747, 99752, 99753 (reps 1, 2, 3). Values are medians across reps.


## small image: build time (s)

Time from build start to image pushed, measured inside the job (excludes pod scheduling, clone and buildx builder scale-up).

| tool | cold | warm-nochange | warm-codechange | warm-depchange | n |
|---|---|---|---|---|---|
| kaniko | 75 | 17 | 22 | 62 | 2 |
| buildah | 121 | 62 | 72 | 111 | 3 |
| buildkit-dl | 76 | 7.3 | 26 | 68 | 3 |
| buildx | 76 | 4.2 | 9.1 | 55 | 3 |
| buildah (localonly) | 72 | 20 | 26 | 58 | 3 |

## small image: total job duration (s, GitLab)

| tool | cold | warm-nochange | warm-codechange | warm-depchange |
|---|---|---|---|---|
| kaniko | 104 | 91 | 73 | 178 |
| buildah | 191 | 177 | 189 | 228 |
| buildkit-dl | 97 | 49 | 127 | 149 |
| buildx | 120 | 25 | 163 | 181 |
| buildah (localonly) | 111 | 59 | 82 | 97 |

## small image: resources and output (cold build)

| tool | CPU s | peak mem GB | layers | compressed MB |
|---|---|---|---|---|
| kaniko | 64 | 2.4 | 14 | 245 |
| buildah | 66 | 1.8 | 9.0 | 220 |
| buildkit-dl | 62 | 1.1 | 10 | 211 |
| buildx | 67 | 1.1 | 10 | 211 |
| buildah (localonly) | 82 | 1.7 | 9.0 | 217 |

## large image: build time (s)

Time from build start to image pushed, measured inside the job (excludes pod scheduling, clone and buildx builder scale-up).

| tool | cold | warm-nochange | warm-codechange | warm-depchange | n |
|---|---|---|---|---|---|
| kaniko | 96 | 9.5 | 47 | 85 | 3 |
| buildah | 181 | 102 | 138 | 179 | 3 |
| buildkit-dl | 87 | 7.5 | 47 | 92 | 3 |
| buildx | 87 | 5.2 | 30 | 79 | 3 |
| buildah (localonly) | 76 | 18 | 38 | 75 | 3 |

## large image: total job duration (s, GitLab)

| tool | cold | warm-nochange | warm-codechange | warm-depchange |
|---|---|---|---|---|
| kaniko | 138 | 76 | 107 | 147 |
| buildah | 249 | 176 | 200 | 251 |
| buildkit-dl | 116 | 50 | 68 | 107 |
| buildx | 132 | 51 | 75 | 126 |
| buildah (localonly) | 147 | 91 | 99 | 144 |

## large image: resources and output (cold build)

| tool | CPU s | peak mem GB | layers | compressed MB |
|---|---|---|---|---|
| kaniko | 122 | 4.8 | 16 | 165 |
| buildah | 142 | 2.4 | 11 | 169 |
| buildkit-dl | 107 | 2.4 | 12 | 163 |
| buildx | 121 | 3.3 | 12 | 163 |
| buildah (localonly) | 127 | 2.4 | 11 | 164 |

## buildx builder cold start (scale 0 → ready)

Median 13 s over 3 reps (values: 122.76, 12.53, 13.13).


## Job queue time (s, GitLab; mostly Autopilot pod/node provisioning)

| tool | median | max |
|---|---|---|
| kaniko | 3.0 | 189 |
| buildah | 2.8 | 245 |
| buildkit-dl | 3.2 | 186 |
| buildx | 3.1 | 237 |
| buildah (localonly) | 3.0 | 146 |
