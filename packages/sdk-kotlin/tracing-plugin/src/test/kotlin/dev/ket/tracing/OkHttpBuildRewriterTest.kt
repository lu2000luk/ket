package dev.ket.tracing

import org.objectweb.asm.ClassReader
import org.objectweb.asm.ClassVisitor
import org.objectweb.asm.ClassWriter
import org.objectweb.asm.MethodVisitor
import org.objectweb.asm.Opcodes
import kotlin.test.Test
import kotlin.test.assertEquals

// 21 §6.3: the plugin's bytecode rewrite of OkHttpClient.Builder.build() calls.
class OkHttpBuildRewriterTest {
    /** `class App { OkHttpClient client(OkHttpClient.Builder b) { return b.build(); } String s(Object o) { return o.toString(); } }` */
    private fun app(): ByteArray {
        val cw = ClassWriter(ClassWriter.COMPUTE_MAXS)
        cw.visit(Opcodes.V11, Opcodes.ACC_PUBLIC, "App", null, "java/lang/Object", null)
        cw.visitMethod(Opcodes.ACC_PUBLIC, "client", "(Lokhttp3/OkHttpClient\$Builder;)Lokhttp3/OkHttpClient;", null, null).apply {
            visitCode()
            visitVarInsn(Opcodes.ALOAD, 1)
            visitMethodInsn(Opcodes.INVOKEVIRTUAL, "okhttp3/OkHttpClient\$Builder", "build", "()Lokhttp3/OkHttpClient;", false)
            visitInsn(Opcodes.ARETURN)
            visitMaxs(0, 0)
            visitEnd()
        }
        cw.visitMethod(Opcodes.ACC_PUBLIC, "s", "(Ljava/lang/Object;)Ljava/lang/String;", null, null).apply {
            visitCode()
            visitVarInsn(Opcodes.ALOAD, 1)
            visitMethodInsn(Opcodes.INVOKEVIRTUAL, "java/lang/Object", "toString", "()Ljava/lang/String;", false)
            visitInsn(Opcodes.ARETURN)
            visitMaxs(0, 0)
            visitEnd()
        }
        cw.visitEnd()
        return cw.toByteArray()
    }

    private fun calls(b: ByteArray): List<String> {
        val out = ArrayList<String>()
        ClassReader(b).accept(object : ClassVisitor(Opcodes.ASM9) {
            override fun visitMethod(a: Int, n: String?, d: String?, s: String?, e: Array<out String>?) = object : MethodVisitor(Opcodes.ASM9) {
                override fun visitMethodInsn(op: Int, owner: String, name: String, desc: String, itf: Boolean) {
                    out.add("${if (op == Opcodes.INVOKESTATIC) "static" else "virtual"} $owner.$name$desc")
                }
            }
        }, 0)
        return out
    }

    @Test
    fun `build calls go through KetOkHttp, other calls stay`() {
        val cw = ClassWriter(0)
        ClassReader(app()).accept(OkHttpBuildRewriter(cw), 0)
        assertEquals(
            listOf(
                "static dev/ket/android/KetOkHttp.build(Lokhttp3/OkHttpClient\$Builder;)Lokhttp3/OkHttpClient;",
                "virtual java/lang/Object.toString()Ljava/lang/String;",
            ),
            calls(cw.toByteArray()),
        )
    }
}
