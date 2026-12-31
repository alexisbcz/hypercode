# Draws the H of the icon: two satin posts and a glowing bar; see icon.sh. Arguments after --: out.png, white|violet|dark, size, samples
import bpy,sys,math
from mathutils import Vector
out,var,size,samples=sys.argv[sys.argv.index('--')+1:][:4]; size=int(size); samples=int(samples)
bpy.ops.wm.read_factory_settings(use_empty=True); sc=bpy.context.scene
def mat(name,color,rough=.35,metal=0,emit=None,strength=0,coat=.6):
    m=bpy.data.materials.new(name); m.use_nodes=True; n=next(x for x in m.node_tree.nodes if x.type=='BSDF_PRINCIPLED'); i=n.inputs
    i['Base Color'].default_value=(*color,1); i['Roughness'].default_value=rough; i['Metallic'].default_value=metal
    if 'Coat Weight' in i: i['Coat Weight'].default_value=coat; i['Coat Roughness'].default_value=.12
    if emit: i['Emission Color'].default_value=(*emit,1); i['Emission Strength'].default_value=strength
    return m
V={'white':((.80,.78,1.0),(.0,.75,.45)),'violet':((.16,.07,.88),(.0,.75,.45)),'dark':((.02,.018,.05),(.0,.75,.45))}[var]
post=mat('post',V[0]); bar=mat('bar',(.0,.10,.05),.25,0,(.012,.66,.33),1.0,.35)
def box(n,sx,sy,sz,x,y,z,m,b):
    bpy.ops.mesh.primitive_cube_add(size=1,location=(x,y,z)); o=bpy.context.object; o.name=n; o.scale=(sx,sy,sz); bpy.ops.object.transform_apply(scale=True)
    o.data.materials.append(m); k=o.modifiers.new('b','BEVEL'); k.width=b; k.segments=10; k.limit_method='NONE'; bpy.ops.object.shade_smooth(); return o
st,H,D,W=.375,1.05,.34,1.12
box('L',st,D,H,-W/2+st/2,0,0,post,.045); box('R',st,D,H,W/2-st/2,0,0,post,.045); box('B',W-2*st+.10,D*.72,.27,0,0,0,bar,.035)
cam=bpy.data.cameras.new('c'); cam.type='ORTHO'; cam.ortho_scale=1.70; c=bpy.data.objects.new('c',cam); sc.collection.objects.link(c); sc.camera=c
yaw,pitch=math.radians(-27),math.radians(21); d=Vector((math.sin(yaw)*math.cos(pitch),-math.cos(yaw)*math.cos(pitch),math.sin(pitch)))
c.location=d*6; c.rotation_euler=(-d).to_track_quat('-Z','Y').to_euler()
def area(loc,power,sz,col):
    l=bpy.data.lights.new('a','AREA'); l.energy=power; l.size=sz; l.color=col; o=bpy.data.objects.new('a',l); o.location=loc; o.rotation_euler=(-Vector(loc)).to_track_quat('-Z','Y').to_euler(); sc.collection.objects.link(o)
area((.6,-2.6,3.0),190,1.1,(1,.98,1)); area((-.5,.4,4),130,1.6,(1,1,1)); area((-4,-1.2,.3),70,1.5,(.35,.25,1)); area((3,-2,-2.5),30,2,(.3,.2,1))
l=bpy.data.lights.new('p','POINT'); l.energy=1.5; l.color=(.05,1,.55); l.shadow_soft_size=.12; o=bpy.data.objects.new('p',l); o.visible_glossy=False; o.location=(0,-.24,0); sc.collection.objects.link(o)
w=bpy.data.worlds.new('w'); sc.world=w; w.use_nodes=True; g=next(x for x in w.node_tree.nodes if x.type=='BACKGROUND'); g.inputs[0].default_value=(.20,.16,.55,1); g.inputs[1].default_value=.42
sc.render.engine='CYCLES'; sc.cycles.samples=samples; sc.cycles.use_denoising=True; sc.cycles.device='CPU'; sc.render.threads_mode='FIXED'; sc.render.threads=5
sc.render.film_transparent=True; sc.render.resolution_x=sc.render.resolution_y=size; sc.view_settings.view_transform='Standard'
sc.render.image_settings.file_format='PNG'; sc.render.image_settings.color_mode='RGBA'; sc.render.filepath=out; bpy.ops.render.render(write_still=True)
