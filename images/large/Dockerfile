# Large bake-off image: multi-stage Maven build of spring-petclinic (~15 instructions).
# BASE_PREFIX selects the registry for Docker Hub base images (CI uses mirror.gcr.io).
ARG BASE_PREFIX=mirror.gcr.io/library

FROM ${BASE_PREFIX}/eclipse-temurin:21-jdk-noble AS build
WORKDIR /src
COPY .mvn/ .mvn/
COPY mvnw pom.xml ./
RUN ./mvnw -B -q -ntp dependency:go-offline
COPY src/ src/
RUN ./mvnw -B -q -ntp package -DskipTests -Dcheckstyle.skip -Dspring-javaformat.skip -Djacoco.skip \
    && cp target/spring-petclinic-*.jar /src/app.jar
RUN java -Djarmode=tools -jar /src/app.jar extract --layers --launcher --destination /extracted

FROM ${BASE_PREFIX}/eclipse-temurin:21-jre-noble
RUN apt-get update \
    && apt-get install -y --no-install-recommends curl fontconfig fonts-dejavu-core tzdata \
    && rm -rf /var/lib/apt/lists/*
RUN groupadd --system --gid 10001 app \
    && useradd --system --uid 10001 --gid app --home-dir /app --shell /usr/sbin/nologin app
WORKDIR /app
ENV JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=75 -XX:+ExitOnOutOfMemoryError" \
    SERVER_PORT=8080
COPY --from=build /extracted/dependencies/ ./
COPY --from=build /extracted/spring-boot-loader/ ./
COPY --from=build /extracted/snapshot-dependencies/ ./
COPY --from=build /extracted/application/ ./
USER 10001
EXPOSE 8080
ENTRYPOINT ["java", "org.springframework.boot.loader.launch.JarLauncher"]
