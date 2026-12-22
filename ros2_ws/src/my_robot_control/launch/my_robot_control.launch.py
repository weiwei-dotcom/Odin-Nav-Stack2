"""Launch file for my_robot_control (ROS 2)."""

from launch import LaunchDescription
from launch.actions import DeclareLaunchArgument, OpaqueFunction
from launch.substitutions import LaunchConfiguration
from launch_ros.actions import Node

# name -> (type, default)
BRIDGE_PARAMETERS = {
    'cmd_vel_topic': (str, '/cmd_vel'),
    'target_topic': (str, '/motion_ctrl/qr/set_velocity'),
    'max_linear_vel': (float, 0.5),
    'max_angular_vel': (float, 0.8),
    'cmd_vel_timeout': (float, 0.4),
    'publish_rate': (float, 50.0),
}

_DESCRIPTIONS = {
    'cmd_vel_topic': 'Input geometry_msgs/msg/Twist topic to subscribe to',
    'target_topic': 'Output geometry_msgs/msg/Twist topic to publish to',
    'max_linear_vel': 'Maximum forward/backward speed clamp [m/s]',
    'max_angular_vel': 'Maximum yaw rate clamp [rad/s]',
    'cmd_vel_timeout': 'Watchdog timeout before zero velocity [s]',
    'publish_rate': 'Output publish/control rate [Hz]',
}


def _default_text(kind, default):
    return str(default)


def _typed_parameters(context):
    params = {}
    for name, (kind, _) in BRIDGE_PARAMETERS.items():
        text = LaunchConfiguration(name).perform(context).strip()
        if kind is float:
            params[name] = float(text)
        else:
            params[name] = text
    return params


def _launch_bridge(context, *args, **kwargs):
    return [Node(
        package='my_robot_control',
        executable='my_robot_cmd_vel_bridge',
        name='my_robot_cmd_vel_bridge',
        output='screen',
        parameters=[_typed_parameters(context)],
    )]


def generate_launch_description():
    arguments = [
        DeclareLaunchArgument(
            name, default_value=_default_text(kind, default),
            description=_DESCRIPTIONS.get(name, name))
        for name, (kind, default) in BRIDGE_PARAMETERS.items()
    ]
    return LaunchDescription([*arguments, OpaqueFunction(function=_launch_bridge)])
