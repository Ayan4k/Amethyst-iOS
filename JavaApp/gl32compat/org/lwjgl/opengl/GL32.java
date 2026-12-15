package org.lwjgl.opengl;

import java.nio.ByteBuffer;
import java.nio.FloatBuffer;
import java.nio.IntBuffer;
import java.nio.LongBuffer;
import java.nio.ShortBuffer;
import org.lwjgl.PointerBuffer;

/**
 * LWJGL 2 compatibility layer for the GL 3.2 sync entry points.
 *
 * The bundled LWJGL 3 fat jar replaces LWJGL 2's org.lwjgl.opengl.GL32 with LWJGL 3's, whose
 * glFenceSync(int, int) returns a raw long and which has no GLSync wrapper class at all. LWJGL 2
 * code, and libraries compiled against it such as the Wardrobe hover-outline path, calls
 * glFenceSync(II)Lorg/lwjgl/opengl/GLSync;, so the descriptor does not exist and the call fails
 * with NoSuchMethodError. This class restores the LWJGL 2 signatures on top of the LWJGL 3
 * natives and delegates every other GL 3.2 entry point to GL32C so nothing else is lost.
 */
public final class GL32 {
	private GL32() {
	}

	public static final int GL_CONTEXT_PROFILE_MASK = GL32C.GL_CONTEXT_PROFILE_MASK;
	public static final int GL_CONTEXT_CORE_PROFILE_BIT = GL32C.GL_CONTEXT_CORE_PROFILE_BIT;
	public static final int GL_CONTEXT_COMPATIBILITY_PROFILE_BIT = GL32C.GL_CONTEXT_COMPATIBILITY_PROFILE_BIT;
	public static final int GL_MAX_VERTEX_OUTPUT_COMPONENTS = GL32C.GL_MAX_VERTEX_OUTPUT_COMPONENTS;
	public static final int GL_MAX_GEOMETRY_INPUT_COMPONENTS = GL32C.GL_MAX_GEOMETRY_INPUT_COMPONENTS;
	public static final int GL_MAX_GEOMETRY_OUTPUT_COMPONENTS = GL32C.GL_MAX_GEOMETRY_OUTPUT_COMPONENTS;
	public static final int GL_MAX_FRAGMENT_INPUT_COMPONENTS = GL32C.GL_MAX_FRAGMENT_INPUT_COMPONENTS;
	public static final int GL_FIRST_VERTEX_CONVENTION = GL32C.GL_FIRST_VERTEX_CONVENTION;
	public static final int GL_LAST_VERTEX_CONVENTION = GL32C.GL_LAST_VERTEX_CONVENTION;
	public static final int GL_PROVOKING_VERTEX = GL32C.GL_PROVOKING_VERTEX;
	public static final int GL_QUADS_FOLLOW_PROVOKING_VERTEX_CONVENTION = GL32C.GL_QUADS_FOLLOW_PROVOKING_VERTEX_CONVENTION;
	public static final int GL_TEXTURE_CUBE_MAP_SEAMLESS = GL32C.GL_TEXTURE_CUBE_MAP_SEAMLESS;
	public static final int GL_SAMPLE_POSITION = GL32C.GL_SAMPLE_POSITION;
	public static final int GL_SAMPLE_MASK = GL32C.GL_SAMPLE_MASK;
	public static final int GL_SAMPLE_MASK_VALUE = GL32C.GL_SAMPLE_MASK_VALUE;
	public static final int GL_TEXTURE_2D_MULTISAMPLE = GL32C.GL_TEXTURE_2D_MULTISAMPLE;
	public static final int GL_PROXY_TEXTURE_2D_MULTISAMPLE = GL32C.GL_PROXY_TEXTURE_2D_MULTISAMPLE;
	public static final int GL_TEXTURE_2D_MULTISAMPLE_ARRAY = GL32C.GL_TEXTURE_2D_MULTISAMPLE_ARRAY;
	public static final int GL_PROXY_TEXTURE_2D_MULTISAMPLE_ARRAY = GL32C.GL_PROXY_TEXTURE_2D_MULTISAMPLE_ARRAY;
	public static final int GL_MAX_SAMPLE_MASK_WORDS = GL32C.GL_MAX_SAMPLE_MASK_WORDS;
	public static final int GL_MAX_COLOR_TEXTURE_SAMPLES = GL32C.GL_MAX_COLOR_TEXTURE_SAMPLES;
	public static final int GL_MAX_DEPTH_TEXTURE_SAMPLES = GL32C.GL_MAX_DEPTH_TEXTURE_SAMPLES;
	public static final int GL_MAX_INTEGER_SAMPLES = GL32C.GL_MAX_INTEGER_SAMPLES;
	public static final int GL_TEXTURE_BINDING_2D_MULTISAMPLE = GL32C.GL_TEXTURE_BINDING_2D_MULTISAMPLE;
	public static final int GL_TEXTURE_BINDING_2D_MULTISAMPLE_ARRAY = GL32C.GL_TEXTURE_BINDING_2D_MULTISAMPLE_ARRAY;
	public static final int GL_TEXTURE_SAMPLES = GL32C.GL_TEXTURE_SAMPLES;
	public static final int GL_TEXTURE_FIXED_SAMPLE_LOCATIONS = GL32C.GL_TEXTURE_FIXED_SAMPLE_LOCATIONS;
	public static final int GL_SAMPLER_2D_MULTISAMPLE = GL32C.GL_SAMPLER_2D_MULTISAMPLE;
	public static final int GL_INT_SAMPLER_2D_MULTISAMPLE = GL32C.GL_INT_SAMPLER_2D_MULTISAMPLE;
	public static final int GL_UNSIGNED_INT_SAMPLER_2D_MULTISAMPLE = GL32C.GL_UNSIGNED_INT_SAMPLER_2D_MULTISAMPLE;
	public static final int GL_SAMPLER_2D_MULTISAMPLE_ARRAY = GL32C.GL_SAMPLER_2D_MULTISAMPLE_ARRAY;
	public static final int GL_INT_SAMPLER_2D_MULTISAMPLE_ARRAY = GL32C.GL_INT_SAMPLER_2D_MULTISAMPLE_ARRAY;
	public static final int GL_UNSIGNED_INT_SAMPLER_2D_MULTISAMPLE_ARRAY = GL32C.GL_UNSIGNED_INT_SAMPLER_2D_MULTISAMPLE_ARRAY;
	public static final int GL_DEPTH_CLAMP = GL32C.GL_DEPTH_CLAMP;
	public static final int GL_GEOMETRY_SHADER = GL32C.GL_GEOMETRY_SHADER;
	public static final int GL_GEOMETRY_VERTICES_OUT = GL32C.GL_GEOMETRY_VERTICES_OUT;
	public static final int GL_GEOMETRY_INPUT_TYPE = GL32C.GL_GEOMETRY_INPUT_TYPE;
	public static final int GL_GEOMETRY_OUTPUT_TYPE = GL32C.GL_GEOMETRY_OUTPUT_TYPE;
	public static final int GL_MAX_GEOMETRY_TEXTURE_IMAGE_UNITS = GL32C.GL_MAX_GEOMETRY_TEXTURE_IMAGE_UNITS;
	public static final int GL_MAX_GEOMETRY_UNIFORM_COMPONENTS = GL32C.GL_MAX_GEOMETRY_UNIFORM_COMPONENTS;
	public static final int GL_MAX_GEOMETRY_OUTPUT_VERTICES = GL32C.GL_MAX_GEOMETRY_OUTPUT_VERTICES;
	public static final int GL_MAX_GEOMETRY_TOTAL_OUTPUT_COMPONENTS = GL32C.GL_MAX_GEOMETRY_TOTAL_OUTPUT_COMPONENTS;
	public static final int GL_LINES_ADJACENCY = GL32C.GL_LINES_ADJACENCY;
	public static final int GL_LINE_STRIP_ADJACENCY = GL32C.GL_LINE_STRIP_ADJACENCY;
	public static final int GL_TRIANGLES_ADJACENCY = GL32C.GL_TRIANGLES_ADJACENCY;
	public static final int GL_TRIANGLE_STRIP_ADJACENCY = GL32C.GL_TRIANGLE_STRIP_ADJACENCY;
	public static final int GL_FRAMEBUFFER_INCOMPLETE_LAYER_TARGETS = GL32C.GL_FRAMEBUFFER_INCOMPLETE_LAYER_TARGETS;
	public static final int GL_FRAMEBUFFER_ATTACHMENT_LAYERED = GL32C.GL_FRAMEBUFFER_ATTACHMENT_LAYERED;
	public static final int GL_PROGRAM_POINT_SIZE = GL32C.GL_PROGRAM_POINT_SIZE;
	public static final int GL_MAX_SERVER_WAIT_TIMEOUT = GL32C.GL_MAX_SERVER_WAIT_TIMEOUT;
	public static final int GL_OBJECT_TYPE = GL32C.GL_OBJECT_TYPE;
	public static final int GL_SYNC_CONDITION = GL32C.GL_SYNC_CONDITION;
	public static final int GL_SYNC_STATUS = GL32C.GL_SYNC_STATUS;
	public static final int GL_SYNC_FLAGS = GL32C.GL_SYNC_FLAGS;
	public static final int GL_SYNC_FENCE = GL32C.GL_SYNC_FENCE;
	public static final int GL_SYNC_GPU_COMMANDS_COMPLETE = GL32C.GL_SYNC_GPU_COMMANDS_COMPLETE;
	public static final int GL_UNSIGNALED = GL32C.GL_UNSIGNALED;
	public static final int GL_SIGNALED = GL32C.GL_SIGNALED;
	public static final int GL_SYNC_FLUSH_COMMANDS_BIT = GL32C.GL_SYNC_FLUSH_COMMANDS_BIT;
	public static final int GL_ALREADY_SIGNALED = GL32C.GL_ALREADY_SIGNALED;
	public static final int GL_TIMEOUT_EXPIRED = GL32C.GL_TIMEOUT_EXPIRED;
	public static final int GL_CONDITION_SATISFIED = GL32C.GL_CONDITION_SATISFIED;
	public static final int GL_WAIT_FAILED = GL32C.GL_WAIT_FAILED;

	public static GLSync glFenceSync(int condition, int flags) {
		return new GLSync(GL32C.glFenceSync(condition, flags));
	}

	public static boolean glIsSync(GLSync sync) {
		return GL32C.glIsSync(sync.getPointer());
	}

	public static void glDeleteSync(GLSync sync) {
		GL32C.glDeleteSync(sync.getPointer());
	}

	public static int glClientWaitSync(GLSync sync, int flags, long timeout) {
		return GL32C.glClientWaitSync(sync.getPointer(), flags, timeout);
	}

	public static void glWaitSync(GLSync sync, int flags, long timeout) {
		GL32C.glWaitSync(sync.getPointer(), flags, timeout);
	}

	public static void nglGetBufferParameteri64v(int p0, int p1, long p2) {
		GL32C.nglGetBufferParameteri64v(p0, p1, p2);
	}
	public static void glGetBufferParameteri64v(int p0, int p1, LongBuffer p2) {
		GL32C.glGetBufferParameteri64v(p0, p1, p2);
	}
	public static long glGetBufferParameteri64(int p0, int p1) {
		return GL32C.glGetBufferParameteri64(p0, p1);
	}
	public static void nglDrawElementsBaseVertex(int p0, int p1, int p2, long p3, int p4) {
		GL32C.nglDrawElementsBaseVertex(p0, p1, p2, p3, p4);
	}
	public static void glDrawElementsBaseVertex(int p0, int p1, int p2, long p3, int p4) {
		GL32C.glDrawElementsBaseVertex(p0, p1, p2, p3, p4);
	}
	public static void glDrawElementsBaseVertex(int p0, int p1, ByteBuffer p2, int p3) {
		GL32C.glDrawElementsBaseVertex(p0, p1, p2, p3);
	}
	public static void glDrawElementsBaseVertex(int p0, ByteBuffer p1, int p2) {
		GL32C.glDrawElementsBaseVertex(p0, p1, p2);
	}
	public static void glDrawElementsBaseVertex(int p0, ShortBuffer p1, int p2) {
		GL32C.glDrawElementsBaseVertex(p0, p1, p2);
	}
	public static void glDrawElementsBaseVertex(int p0, IntBuffer p1, int p2) {
		GL32C.glDrawElementsBaseVertex(p0, p1, p2);
	}
	public static void nglDrawRangeElementsBaseVertex(int p0, int p1, int p2, int p3, int p4, long p5, int p6) {
		GL32C.nglDrawRangeElementsBaseVertex(p0, p1, p2, p3, p4, p5, p6);
	}
	public static void glDrawRangeElementsBaseVertex(int p0, int p1, int p2, int p3, int p4, long p5, int p6) {
		GL32C.glDrawRangeElementsBaseVertex(p0, p1, p2, p3, p4, p5, p6);
	}
	public static void glDrawRangeElementsBaseVertex(int p0, int p1, int p2, int p3, ByteBuffer p4, int p5) {
		GL32C.glDrawRangeElementsBaseVertex(p0, p1, p2, p3, p4, p5);
	}
	public static void glDrawRangeElementsBaseVertex(int p0, int p1, int p2, ByteBuffer p3, int p4) {
		GL32C.glDrawRangeElementsBaseVertex(p0, p1, p2, p3, p4);
	}
	public static void glDrawRangeElementsBaseVertex(int p0, int p1, int p2, ShortBuffer p3, int p4) {
		GL32C.glDrawRangeElementsBaseVertex(p0, p1, p2, p3, p4);
	}
	public static void glDrawRangeElementsBaseVertex(int p0, int p1, int p2, IntBuffer p3, int p4) {
		GL32C.glDrawRangeElementsBaseVertex(p0, p1, p2, p3, p4);
	}
	public static void nglDrawElementsInstancedBaseVertex(int p0, int p1, int p2, long p3, int p4, int p5) {
		GL32C.nglDrawElementsInstancedBaseVertex(p0, p1, p2, p3, p4, p5);
	}
	public static void glDrawElementsInstancedBaseVertex(int p0, int p1, int p2, long p3, int p4, int p5) {
		GL32C.glDrawElementsInstancedBaseVertex(p0, p1, p2, p3, p4, p5);
	}
	public static void glDrawElementsInstancedBaseVertex(int p0, int p1, ByteBuffer p2, int p3, int p4) {
		GL32C.glDrawElementsInstancedBaseVertex(p0, p1, p2, p3, p4);
	}
	public static void glDrawElementsInstancedBaseVertex(int p0, ByteBuffer p1, int p2, int p3) {
		GL32C.glDrawElementsInstancedBaseVertex(p0, p1, p2, p3);
	}
	public static void glDrawElementsInstancedBaseVertex(int p0, ShortBuffer p1, int p2, int p3) {
		GL32C.glDrawElementsInstancedBaseVertex(p0, p1, p2, p3);
	}
	public static void glDrawElementsInstancedBaseVertex(int p0, IntBuffer p1, int p2, int p3) {
		GL32C.glDrawElementsInstancedBaseVertex(p0, p1, p2, p3);
	}
	public static void nglMultiDrawElementsBaseVertex(int p0, long p1, int p2, long p3, int p4, long p5) {
		GL32C.nglMultiDrawElementsBaseVertex(p0, p1, p2, p3, p4, p5);
	}
	public static void glMultiDrawElementsBaseVertex(int p0, IntBuffer p1, int p2, org.lwjgl.PointerBuffer p3, IntBuffer p4) {
		GL32C.glMultiDrawElementsBaseVertex(p0, p1, p2, p3, p4);
	}
	public static void glProvokingVertex(int p0) {
		GL32C.glProvokingVertex(p0);
	}
	public static void glTexImage2DMultisample(int p0, int p1, int p2, int p3, int p4, boolean p5) {
		GL32C.glTexImage2DMultisample(p0, p1, p2, p3, p4, p5);
	}
	public static void glTexImage3DMultisample(int p0, int p1, int p2, int p3, int p4, int p5, boolean p6) {
		GL32C.glTexImage3DMultisample(p0, p1, p2, p3, p4, p5, p6);
	}
	public static void nglGetMultisamplefv(int p0, int p1, long p2) {
		GL32C.nglGetMultisamplefv(p0, p1, p2);
	}
	public static void glGetMultisamplefv(int p0, int p1, FloatBuffer p2) {
		GL32C.glGetMultisamplefv(p0, p1, p2);
	}
	public static float glGetMultisamplef(int p0, int p1) {
		return GL32C.glGetMultisamplef(p0, p1);
	}
	public static void glSampleMaski(int p0, int p1) {
		GL32C.glSampleMaski(p0, p1);
	}
	public static void glFramebufferTexture(int p0, int p1, int p2, int p3) {
		GL32C.glFramebufferTexture(p0, p1, p2, p3);
	}
	public static boolean nglIsSync(long p0) {
		return GL32C.nglIsSync(p0);
	}
	public static void nglDeleteSync(long p0) {
		GL32C.nglDeleteSync(p0);
	}
	public static int nglClientWaitSync(long p0, int p1, long p2) {
		return GL32C.nglClientWaitSync(p0, p1, p2);
	}
	public static void nglWaitSync(long p0, int p1, long p2) {
		GL32C.nglWaitSync(p0, p1, p2);
	}
	public static void nglGetInteger64v(int p0, long p1) {
		GL32C.nglGetInteger64v(p0, p1);
	}
	public static void glGetInteger64v(int p0, LongBuffer p1) {
		GL32C.glGetInteger64v(p0, p1);
	}
	public static long glGetInteger64(int p0) {
		return GL32C.glGetInteger64(p0);
	}
	public static void nglGetInteger64i_v(int p0, int p1, long p2) {
		GL32C.nglGetInteger64i_v(p0, p1, p2);
	}
	public static void glGetInteger64i_v(int p0, int p1, LongBuffer p2) {
		GL32C.glGetInteger64i_v(p0, p1, p2);
	}
	public static long glGetInteger64i(int p0, int p1) {
		return GL32C.glGetInteger64i(p0, p1);
	}
	public static void nglGetSynciv(long p0, int p1, int p2, long p3, long p4) {
		GL32C.nglGetSynciv(p0, p1, p2, p3, p4);
	}
	public static void glGetSynciv(long p0, int p1, IntBuffer p2, IntBuffer p3) {
		GL32C.glGetSynciv(p0, p1, p2, p3);
	}
	public static int glGetSynci(long p0, int p1, IntBuffer p2) {
		return GL32C.glGetSynci(p0, p1, p2);
	}
	public static void glGetBufferParameteri64v(int p0, int p1, long[] p2) {
		GL32C.glGetBufferParameteri64v(p0, p1, p2);
	}
	public static void glMultiDrawElementsBaseVertex(int p0, int[] p1, int p2, org.lwjgl.PointerBuffer p3, int[] p4) {
		GL32C.glMultiDrawElementsBaseVertex(p0, p1, p2, p3, p4);
	}
	public static void glGetMultisamplefv(int p0, int p1, float[] p2) {
		GL32C.glGetMultisamplefv(p0, p1, p2);
	}
	public static void glGetInteger64v(int p0, long[] p1) {
		GL32C.glGetInteger64v(p0, p1);
	}
	public static void glGetInteger64i_v(int p0, int p1, long[] p2) {
		GL32C.glGetInteger64i_v(p0, p1, p2);
	}
	public static void glGetSynciv(long p0, int p1, int[] p2, int[] p3) {
		GL32C.glGetSynciv(p0, p1, p2, p3);
	}
}
