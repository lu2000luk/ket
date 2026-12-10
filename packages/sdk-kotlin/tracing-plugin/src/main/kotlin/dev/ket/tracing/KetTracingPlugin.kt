package dev.ket.tracing

import com.android.build.api.instrumentation.AsmClassVisitorFactory
import com.android.build.api.instrumentation.ClassContext
import com.android.build.api.instrumentation.ClassData
import com.android.build.api.instrumentation.FramesComputationMode
import com.android.build.api.instrumentation.InstrumentationParameters
import com.android.build.api.instrumentation.InstrumentationScope
import com.android.build.api.variant.AndroidComponentsExtension
import org.gradle.api.Plugin
import org.gradle.api.Project
import org.objectweb.asm.ClassVisitor
import org.objectweb.asm.MethodVisitor
import org.objectweb.asm.Opcodes

/** `plugins { id("dev.ket.tracing") }` in an Android app: OkHttp spans without a code change (21 §6.3). */
public class KetTracingPlugin : Plugin<Project> {
    override fun apply(project: Project) {
        project.plugins.withId("com.android.application") {
            val ac = project.extensions.getByType(AndroidComponentsExtension::class.java)
            ac.onVariants(ac.selector().all()) { v ->
                v.instrumentation.transformClassesWith(OkHttpBuildFactory::class.java, InstrumentationScope.ALL) {}
                v.instrumentation.setAsmFramesComputationMode(FramesComputationMode.COPY_FRAMES)
            }
        }
    }
}

public abstract class OkHttpBuildFactory : AsmClassVisitorFactory<InstrumentationParameters.None> {
    override fun createClassVisitor(classContext: ClassContext, nextClassVisitor: ClassVisitor): ClassVisitor =
        OkHttpBuildRewriter(nextClassVisitor)

    // OkHttp itself and the SDK (KetOkHttp.build calls build()) stay as they are
    override fun isInstrumentable(classData: ClassData): Boolean =
        !classData.className.startsWith("okhttp3.") && !classData.className.startsWith("dev.ket.")
}

/** Replaces `OkHttpClient.Builder.build()` with `KetOkHttp.build(builder)`: same stack in, same type out. */
public class OkHttpBuildRewriter(next: ClassVisitor) : ClassVisitor(Opcodes.ASM9, next) {
    override fun visitMethod(access: Int, name: String?, desc: String?, sig: String?, ex: Array<out String>?): MethodVisitor {
        val mv = super.visitMethod(access, name, desc, sig, ex)
        return object : MethodVisitor(Opcodes.ASM9, mv) {
            override fun visitMethodInsn(op: Int, owner: String, name: String, desc: String, itf: Boolean) {
                if (op == Opcodes.INVOKEVIRTUAL && owner == BUILDER && name == "build" && desc == "()Lokhttp3/OkHttpClient;") {
                    super.visitMethodInsn(Opcodes.INVOKESTATIC, KET, "build", "(L$BUILDER;)Lokhttp3/OkHttpClient;", false)
                } else {
                    super.visitMethodInsn(op, owner, name, desc, itf)
                }
            }
        }
    }

    private companion object {
        const val BUILDER = "okhttp3/OkHttpClient\$Builder"
        const val KET = "dev/ket/android/KetOkHttp"
    }
}
